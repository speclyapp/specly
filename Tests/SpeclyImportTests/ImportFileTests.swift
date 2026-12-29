import Foundation
import SpeclyCore
import SpeclyImport
import SpeclyTestSupport
import Testing

/// The path the Import sheet takes for a chosen, dropped or opened file.
@Suite struct ImportFileTests {
    private func read(_ path: String) throws -> ImportResult {
        let url = Fixtures.url("import/paw/\(path)")
        try #require(ImportFile.format(of: Data(contentsOf: url), fileName: url.lastPathComponent) == .paw)
        return try ImportFile.paw(contentsOf: url)
    }

    @Test(arguments: [("full-v11/petstore.paw", "Pet Store Paw"), ("legacy-v7/legacy.paw", "legacy")])
    func opensPawDocuments(path: String, name: String) throws {
        let result = try read(path)
        #expect(result.collection.name == name)
        #expect(result.report.source == .paw)
        #expect(result.report.counts.requests > 0)
    }

    @Test(arguments: [
        ("not-coredata.paw", ImportError.Kind.notPaw, "is not a Paw document"),
        ("other-coredata-model.paw", .notPaw, "is not a Paw document"),
        ("truncated-header.paw", .invalidPaw, "is damaged or incomplete"),
        ("corrupt-bplist.paw", .invalidPaw, "is damaged or incomplete"),
        ("unsupported-v1.paw", .unsupportedVersion, "a version of Paw that Specly cannot read"),
        ("unsupported-v99.paw", .unsupportedVersion, "a version of Paw that Specly cannot read"),
    ])
    func saysWhyAPawDocumentCannotBeRead(file: String, kind: ImportError.Kind, text: String) throws {
        do {
            _ = try read("errors/\(file)")
            Issue.record("\(file) must not import")
        } catch let error as ImportError {
            #expect(error.kind == kind)
            #expect(error.message.contains(text))
            #expect(error.message.contains(file))
            #expect(!error.message.contains("JSON"))
        }
    }

    @Test func tellsFormatsApart() throws {
        let paw = try Data(contentsOf: Fixtures.url("import/paw/full-v11/petstore.paw"))
        #expect(ImportFile.format(of: paw, fileName: "renamed.json") == .paw)
        #expect(ImportFile.format(of: Data(#"{"info":{"name":"A"},"item":[]}"#.utf8), fileName: "a.json") == .postman)
        #expect(ImportFile.format(of: Data(#"{"openapi":"3.1.0"}"#.utf8), fileName: "a.json") == .openAPI)
        #expect(ImportFile.format(of: Data(#"{"swagger":"2.0"}"#.utf8), fileName: "a.json") == .openAPI)
        #expect(ImportFile.format(of: Data("openapi: 3.1.0".utf8), fileName: "a.YML") == .openAPI)
        #expect(ImportFile.format(of: Data("not json".utf8), fileName: "a.json") == .postman)
    }
}
