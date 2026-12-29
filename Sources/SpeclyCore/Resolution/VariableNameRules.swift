import Foundation

/// Which variable names an editor may write.
///
/// The rules apply to what the user types. A name that was already stored (an environment file, an import) is
/// left alone, so one unusual name in a file never blocks saving the other variables.
public enum VariableNameRules {
    public enum Problem: Equatable, Sendable {
        /// Not made of letters, digits, `_`, `.` and `-`, or starts with `$`.
        case malformed
        /// Filled in by Specly itself, see ``builtIn``.
        case builtIn
    }

    /// Variables the server or the session fill.
    public static let builtIn: Set<String> = ["baseUrl", "origin", "accessToken", "refreshToken", "tokenType"]

    /// - Parameters:
    ///   - original: the name the row was loaded with; nil for a new row.
    ///   - allowsBaseURL: true on an environment of a collection on disk, where `baseUrl` is the user's own value
    ///     (`environments/<name>.yaml`) and Specly has nothing else to fill it with.
    public static func problem(name: String, original: String?, allowsBaseURL: Bool) -> Problem? {
        if let original, original == name { return nil }
        guard isWellFormed(name) else { return .malformed }
        if allowsBaseURL, name == "baseUrl" { return nil }
        return builtIn.contains(name) ? .builtIn : nil
    }

    public static func isWellFormed(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix("$")
            && name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "_.-".unicodeScalars.contains($0) }
    }
}
