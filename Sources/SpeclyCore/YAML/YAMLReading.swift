import Foundation
import Yams

/// An error in a collection file, with the file and the key path where it was found.
public struct CollectionError: Error, Equatable, Sendable, CustomStringConvertible {
    public enum Code: String, Codable, Sendable {
        case unreadable
        case invalidYAML
        case missingKey
        case wrongType
        case unknownKey
        case invalidValue
        case unsupportedFormat
        case secretWithValue
        case duplicateName
    }

    public var code: Code
    /// Path of the file relative to the collection root.
    public var file: String
    /// Dotted key path inside the file, for example `headers[1].name`. Empty for the whole file.
    public var path: String
    public var message: String

    public init(_ code: Code, file: String, path: String = "", _ message: String) {
        self.code = code
        self.file = file
        self.path = path
        self.message = message
    }

    public var description: String {
        path.isEmpty ? "\(file): \(message)" : "\(file) at \(path): \(message)"
    }
}

/// So an alert names the file and the reason, not "CollectionError error 1".
extension CollectionError: LocalizedError {
    public var errorDescription: String? { description }
}

/// Reads a mapping node with good error messages and unknown-key detection.
struct MappingReader {
    let file: String
    let path: String
    private var pairs: [(String, Node)] = []
    private var used = Set<String>()

    init(_ node: Node, file: String, path: String) throws {
        self.file = file
        self.path = path
        if Self.isNull(node) {
            return  // an empty document (or `~`, `null`) is an empty mapping
        }
        guard case .mapping(let m) = node else {
            throw CollectionError(.wrongType, file: file, path: path, "expected a mapping")
        }
        for (k, v) in m {
            guard case .scalar(let ks) = k else {
                throw CollectionError(.wrongType, file: file, path: path, "keys must be plain strings")
            }
            pairs.append((ks.string, v))
        }
    }

    func sub(_ key: String) -> String { path.isEmpty ? key : "\(path).\(key)" }

    /// The value for a key. A YAML 1.2 null (`~`, `null`, `Null`, `NULL` or nothing, unquoted) counts as no value,
    /// the same as leaving the key out.
    mutating func node(_ key: String) -> Node? {
        used.insert(key)
        guard let value = pairs.first(where: { $0.0 == key })?.1, !Self.isNull(value) else { return nil }
        return value
    }

    mutating func string(_ key: String) throws -> String? {
        guard let n = node(key) else { return nil }
        return try Self.scalarString(n, file: file, path: sub(key))
    }

    mutating func requiredString(_ key: String) throws -> String {
        guard let s = try string(key) else {
            if pairs.contains(where: { $0.0 == key }) {
                throw CollectionError(.missingKey, file: file, path: path, "'\(key)' is null; write \"\" for empty text")
            }
            throw CollectionError(.missingKey, file: file, path: path, "missing '\(key)'")
        }
        return s
    }

    mutating func bool(_ key: String) throws -> Bool? {
        guard let n = node(key) else { return nil }
        // YAML 1.2 core booleans only: `yes`, `on` and `tRuE` are not booleans. Quoting is style, so `"true"` is accepted.
        guard case .scalar(let s) = n, case .bool(let b) = YAMLCore.scalar(s.string, tag: Tag.Name.bool.rawValue),
              ["true", "True", "TRUE", "false", "False", "FALSE"].contains(s.string)
        else {
            throw CollectionError(.wrongType, file: file, path: sub(key), "expected true or false")
        }
        return b
    }

    mutating func int(_ key: String) throws -> Int? {
        guard let n = node(key) else { return nil }
        // YAML 1.2 core integers: decimal (`010` is ten), `0o17`, `0x1F`. Quoting is style, so `"1"` is accepted.
        guard case .scalar(let s) = n, case .int(let i) = YAMLCore.scalar(s.string, tag: Tag.Name.int.rawValue) else {
            throw CollectionError(.wrongType, file: file, path: sub(key), "expected an integer")
        }
        return i
    }

    mutating func sequence(_ key: String) throws -> [Node]? {
        guard let n = node(key) else { return nil }
        guard case .sequence(let seq) = n else {
            throw CollectionError(.wrongType, file: file, path: sub(key), "expected a list")
        }
        return Array(seq)
    }

    /// Throws for keys that were never asked for, so typos do not silently drop data.
    func finish() throws {
        for (k, _) in pairs where !used.contains(k) {
            throw CollectionError(.unknownKey, file: file, path: sub(k), "unknown key '\(k)'")
        }
    }

    /// A text value: the scalar exactly as written, so unquoted `yes`, `on`, `007` and `1e3` read as that text.
    static func scalarString(_ n: Node, file: String, path: String) throws -> String {
        if isNull(n) {
            throw CollectionError(.wrongType, file: file, path: path, "expected a string, got null")
        }
        guard case .scalar(let s) = n else {
            throw CollectionError(.wrongType, file: file, path: path, "expected a string")
        }
        return s.string
    }

    /// `true` for a YAML 1.2 null: an unquoted `~`, `null`, `Null`, `NULL` or empty scalar (or an explicit `!!null`).
    static func isNull(_ n: Node) -> Bool {
        n.tag.rawValue == Tag.Name.null.rawValue
    }
}

enum YAMLLoader {
    static func load(_ data: Data, file: String) throws -> Node {
        guard let text = String(data: data, encoding: .utf8) else {
            throw CollectionError(.unreadable, file: file, "not UTF-8 text")
        }
        do {
            return try Yams.compose(yaml: text, YAMLCore.resolver) ?? Node("", Tag(.null))
        } catch {
            throw CollectionError(.invalidYAML, file: file, "\(error)")
        }
    }
}
