import Foundation

/// SemVer 2.0.0 version comparator with lenient 2-part support (`0.1` -> `0.1.0`) for macOS
/// `CFBundleShortVersionString` values.
public struct SemanticVersion: Equatable, Hashable, Comparable, Sendable, CustomStringConvertible {
    public enum PrereleaseIdentifier: Equatable, Hashable, Comparable, Sendable {
        case numeric(UInt64)
        case alphanumeric(String)

        public static func < (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case let (.numeric(a), .numeric(b)): a < b
            case (.numeric, .alphanumeric): true
            case (.alphanumeric, .numeric): false
            case let (.alphanumeric(a), .alphanumeric(b)): a < b
            }
        }
    }

    public let major: UInt64
    public let minor: UInt64
    public let patch: UInt64
    public let prerelease: [PrereleaseIdentifier]

    public init(major: UInt64, minor: UInt64, patch: UInt64, prerelease: [PrereleaseIdentifier] = []) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
    }

    public var description: String {
        let core = "\(major).\(minor).\(patch)"
        guard !prerelease.isEmpty else { return core }
        let suffix = prerelease.map { item -> String in
            switch item {
            case let .numeric(n): String(n)
            case let .alphanumeric(s): s
            }
        }.joined(separator: ".")
        return "\(core)-\(suffix)"
    }

    public static func parse(_ raw: String) -> SemanticVersion? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") {
            text.removeFirst()
        }
        // Strip +build metadata per SemVer 2.0.0 §10.
        if let plus = text.firstIndex(of: "+") {
            text = String(text[..<plus])
        }
        guard !text.isEmpty else { return nil }

        let coreText: String
        let preText: String?
        if let dash = text.firstIndex(of: "-") {
            coreText = String(text[..<dash])
            let remainder = String(text[text.index(after: dash)...])
            guard !remainder.isEmpty else { return nil }
            preText = remainder
        } else {
            coreText = text
            preText = nil
        }

        let parts = coreText.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        guard let major = UInt64(parts[0]),
              let minor = UInt64(parts[1]) else { return nil }
        let patch: UInt64
        if parts.count == 3 {
            guard let p = UInt64(parts[2]) else { return nil }
            patch = p
        } else {
            patch = 0
        }

        var pre: [PrereleaseIdentifier] = []
        if let preText {
            for segment in preText.split(separator: ".", omittingEmptySubsequences: false) {
                guard !segment.isEmpty else { return nil }
                if segment.allSatisfy(\.isASCII), segment.allSatisfy(\.isNumber), let n = UInt64(segment) {
                    pre.append(.numeric(n))
                } else {
                    pre.append(.alphanumeric(String(segment)))
                }
            }
        }
        return SemanticVersion(major: major, minor: minor, patch: patch, prerelease: pre)
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }
        for (a, b) in zip(lhs.prerelease, rhs.prerelease) where a != b {
            return a < b
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

/// Parsed metadata for an available GitHub release of Specly.
public struct AppReleaseInfo: Equatable, Sendable {
    public let version: String
    public let tagName: String
    public let dmgAssetName: String?
    public let dmgURL: URL?
    public let checksumURL: URL?
    public let releaseNotes: String
    public let releasePageURL: URL

    public init(
        version: String,
        tagName: String,
        dmgAssetName: String?,
        dmgURL: URL?,
        checksumURL: URL?,
        releaseNotes: String,
        releasePageURL: URL
    ) {
        self.version = version
        self.tagName = tagName
        self.dmgAssetName = dmgAssetName
        self.dmgURL = dmgURL
        self.checksumURL = checksumURL
        self.releaseNotes = releaseNotes
        self.releasePageURL = releasePageURL
    }
}

/// Lightweight structured block parsed from GitHub Release markdown notes.
public enum ReleaseNoteBlock: Equatable, Sendable {
    case heading(String)
    case bullet(String)
    case paragraph(String)
}

/// Pure, cross-platform GitHub Release update evaluator, checksum parser, and macOS bundle safety checks.
public enum AppUpdatePolicy {
    public static let githubRepo = "speclyapp/specly"
    public static let githubLatestReleaseAPIURL = URL(string: "https://api.github.com/repos/\(githubRepo)/releases/latest")!
    public static let latestReleaseAPIURL = URL(string: "https://account.specly.app/api/updates/latest")!
    /// Ordered update feed endpoints: Specly's cached proxy first (avoids GitHub 60/hr IP rate limits),
    /// with automatic fallback to GitHub's official Releases API.
    public static let releaseCheckEndpoints: [URL] = [
        latestReleaseAPIURL,
        githubLatestReleaseAPIURL,
    ]
    public static let releasesPageURL = URL(string: "https://github.com/\(githubRepo)/releases/latest")!

    /// Coarse User-Agent carrying only app version and CPU architecture (zero device IDs or user identifiers).
    public static func updateUserAgent(currentVersion: String, arch: String = currentArch) -> String {
        "Specly/\(currentVersion) (\(arch))"
    }

    /// Current CPU architecture token (`arm64` or `x86_64`).
    public static var currentArch: String {
        #if arch(arm64)
        "arm64"
        #elseif arch(x86_64)
        "x86_64"
        #else
        "unknown"
        #endif
    }

    /// Evaluates GitHub's `releases/latest` JSON payload against `currentVersion`.
    /// Returns `nil` if the payload is malformed, not newer than `currentVersion`, or a draft.
    public static func evaluateGitHubRelease(
        data: Data,
        currentVersion: String,
        arch: String = currentArch
    ) -> AppReleaseInfo? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        if (root["draft"] as? Bool) == true {
            return nil
        }
        guard let tagName = root["tag_name"] as? String,
              let latest = SemanticVersion.parse(tagName),
              let current = SemanticVersion.parse(currentVersion),
              latest > current else {
            return nil
        }

        let cleanVersion = tagName.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"^[vV]"#, with: "", options: .regularExpression)

        let pageURL: URL = {
            if let raw = root["html_url"] as? String,
               let parsed = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
               parsed.scheme?.lowercased() == "https" {
                return parsed
            }
            return releasesPageURL
        }()

        let notes = ((root["body"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let rawAssets = (root["assets"] as? [[String: Any]]) ?? []
        let assets: [(name: String, url: URL)] = rawAssets.compactMap { entry in
            guard let name = (entry["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty,
                  let rawURL = (entry["browser_download_url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let url = URL(string: rawURL),
                  url.scheme?.lowercased() == "https" else {
                return nil
            }
            return (name, url)
        }

        let matchedDMG = selectMacOSDMG(from: assets, arch: arch)
        let checksumURL: URL? = matchedDMG.flatMap { dmg in
            let exact = dmg.name + ".sha256"
            return assets.first {
                $0.name.caseInsensitiveCompare(exact) == .orderedSame
                    || $0.name.caseInsensitiveCompare("SHA256SUMS") == .orderedSame
                    || $0.name.caseInsensitiveCompare("SHA256SUMS.txt") == .orderedSame
            }?.url
        }

        return AppReleaseInfo(
            version: cleanVersion,
            tagName: tagName,
            dmgAssetName: matchedDMG?.name,
            dmgURL: matchedDMG?.url,
            checksumURL: checksumURL,
            releaseNotes: notes,
            releasePageURL: pageURL
        )
    }

    /// Prefers an architecture-specific `.dmg` when present (`arm64`/`aarch64` or `x64`/`x86_64`),
    /// falling back to a universal `Specly.dmg` / `Specly-universal.dmg`.
    public static func selectMacOSDMG(
        from assets: [(name: String, url: URL)],
        arch: String
    ) -> (name: String, url: URL)? {
        let dmgs = assets.filter { asset in
            let lower = asset.name.lowercased()
            return lower.hasSuffix(".dmg") && !lower.hasSuffix(".sha256")
        }
        guard !dmgs.isEmpty else { return nil }

        let archTokens: [String]
        let otherArchTokens: [String]
        switch arch.lowercased() {
        case "arm64", "aarch64":
            archTokens = ["arm64", "aarch64"]
            otherArchTokens = ["x86_64", "x64", "intel"]
        case "x86_64", "x64":
            archTokens = ["x86_64", "x64", "intel"]
            otherArchTokens = ["arm64", "aarch64"]
        default:
            archTokens = []
            otherArchTokens = []
        }

        if let exactArch = dmgs.first(where: { asset in
            let lower = asset.name.lowercased()
            return archTokens.contains(where: { lower.contains($0) })
        }) {
            return exactArch
        }

        if let universal = dmgs.first(where: { asset in
            let lower = asset.name.lowercased()
            return lower.contains("universal") || !otherArchTokens.contains(where: { lower.contains($0) })
        }) {
            return universal
        }
        return nil
    }

    /// Extracts a 64-character lowercase SHA-256 hex digest from either a single-file `.sha256`
    /// or a multi-line `SHA256SUMS` manifest.
    public static func parseSHA256Digest(from text: String, assetName: String) -> String? {
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }

        for line in lines {
            let tokens = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard tokens.count >= 2, isValidSHA256Hex(tokens[0]) else { continue }
            let rawName = tokens[1].trimmingCharacters(in: CharacterSet(charactersIn: "*"))
            let basename = URL(fileURLWithPath: rawName).lastPathComponent
            if rawName.caseInsensitiveCompare(assetName) == .orderedSame
                || basename.caseInsensitiveCompare(assetName) == .orderedSame {
                return tokens[0].lowercased()
            }
        }

        if lines.count == 1 {
            let first = lines[0].split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
            if isValidSHA256Hex(first) {
                return first.lowercased()
            }
        }
        return nil
    }

    private static func isValidSHA256Hex(_ candidate: String) -> Bool {
        candidate.count == 64 && candidate.unicodeScalars.allSatisfy { scalar in
            (scalar >= "0" && scalar <= "9")
                || (scalar >= "a" && scalar <= "f")
                || (scalar >= "A" && scalar <= "F")
        }
    }

    /// True only when a macOS `.app` bundle sits at a normal writable path on disk (not mounted
    /// inside a read-only DMG under `/Volumes/`, and not quarantined in `/AppTranslocation/`).
    public static func isBundlePathReplaceable(_ bundlePath: String) -> Bool {
        bundlePath.hasSuffix(".app")
            && !bundlePath.hasPrefix("/Volumes/")
            && !bundlePath.contains("/AppTranslocation/")
    }

    /// Lightweight markdown block parser for GitHub Release notes (safe, no HTML injection).
    public static func parseReleaseNotes(_ markdown: String, maxBlocks: Int = 40) -> [ReleaseNoteBlock] {
        var blocks: [ReleaseNoteBlock] = []
        for raw in markdown.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("#") {
                let stripped = line.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
                if !stripped.isEmpty { blocks.append(.heading(stripped)) }
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                let item = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if !item.isEmpty { blocks.append(.bullet(item)) }
            } else {
                blocks.append(.paragraph(line))
            }
            if blocks.count >= maxBlocks { break }
        }
        return blocks
    }

    /// Detached POSIX shell swapper executed after the running Specly process quits.
    /// Arguments: `$1` = PID, `$2` = installed `.app`, `$3` = staged `.app`, `$4` = temp work dir, `$5` = log file.
    public static let atomicSwapScript = """
    exec >>"$5" 2>&1
    echo "$(date) specly-update: target=$2"
    elapsed=0
    while kill -0 "$1" 2>/dev/null && [ "$elapsed" -lt 100 ]; do
      sleep 0.2
      elapsed=$((elapsed + 1))
    done
    if kill -0 "$1" 2>/dev/null; then
      echo "Specly did not exit within 20s; aborting bundle swap"
      rm -rf "$4"
      exit 1
    fi
    backup="$2.specly-backup"
    rm -rf "$backup"
    if mv "$2" "$backup"; then
      if /usr/bin/ditto "$3" "$2"; then
        rm -rf "$backup"
        echo "Specly updated cleanly"
      else
        echo "ditto failed; restoring previous Specly bundle"
        rm -rf "$2"
        mv "$backup" "$2"
      fi
    else
      echo "Could not move existing Specly.app aside"
    fi
    /usr/bin/open "$2"
    rm -rf "$4"
    """
}
