import Foundation
import SpeclyCore
import Testing

@Suite struct CollectionErrorTests {
    @Test func localizedDescriptionNamesTheFileAndTheReason() {
        let error: any Error = CollectionError(.wrongType, file: "environments/local.yaml", path: "variables", "expected a list")
        #expect(error.localizedDescription == "environments/local.yaml at variables: expected a list")
    }

    /// The guide's examples must open as they are written.
    @Test func guideExamplesOpen() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let guide = try String(contentsOf: repo.appendingPathComponent("docs/guide/collections-and-yaml.md"), encoding: .utf8)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("guide-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (heading, file) in [("### Example `collection.yaml`", "collection.yaml"),
                                ("### Example Request (`users/get-user.yaml`)", "users/get-user.yaml"),
                                ("### Example Environment (`environments/local.yaml`)", "environments/local.yaml")] {
            let section = try #require(guide.components(separatedBy: heading).dropFirst().first)
            let yaml = try #require(section.components(separatedBy: "```yaml\n").dropFirst().first?.components(separatedBy: "```").first)
            let url = root.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(yaml.utf8).write(to: url)
        }
        let collection = try CollectionReader().read(at: root)
        #expect(collection.variables.map(\.name) == ["apiVersion"])
        #expect(collection.environments.first?.variables.map(\.name) == ["baseUrl", "userId"])
    }
}
