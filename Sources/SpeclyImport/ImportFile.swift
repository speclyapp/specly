import Foundation

/// A file the user chose, dropped or opened to import: which importer reads it, and what to say when it cannot.
/// The app goes through here, so a `.paw` file never reaches the JSON reader.
public enum ImportFile {
    public enum Format: String, Sendable {
        case postman, paw, openAPI
    }

    /// The first bytes of a Core Data binary store, which a Paw document is.
    private static let coreDataMagic = Data("CoreData".utf8)

    /// The format of `data`. `.paw` and YAML go by the extension, so a broken file is reported as what the user
    /// thinks it is; a Paw document under another name is still recognised.
    public static func format(of data: Data, fileName: String) -> Format {
        switch (fileName as NSString).pathExtension.lowercased() {
        case "paw": return .paw
        case "yaml", "yml": return .openAPI
        default: break
        }
        if data.starts(with: coreDataMagic) { return .paw }
        let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return root?["openapi"] != nil || root?["swagger"] != nil ? .openAPI : .postman
    }

    /// Reads a Paw document. The collection is named after the file when the document has no name.
    /// - Throws: ``ImportError`` with a message for the user, or a file-read error.
    public static func paw(contentsOf url: URL) throws -> ImportResult {
        do {
            return try PawImport.collection(contentsOf: url)
        } catch let error as ImportError {
            throw ImportError(error.kind, message(for: error, fileName: url.lastPathComponent))
        }
    }

    private static func message(for error: ImportError, fileName: String) -> String {
        switch error.kind {
        case .notPaw:
            "“\(fileName)” is not a Paw document: \(error.message)."
        case .invalidPaw:
            "“\(fileName)” is damaged or incomplete. Save it again in Paw, then import the new copy. Details: \(error.message)."
        case .unsupportedVersion:
            "“\(fileName)” was saved by a version of Paw that Specly cannot read. Save it with the latest Paw, then import it again. Details: \(error.message)."
        default:
            error.message
        }
    }
}
