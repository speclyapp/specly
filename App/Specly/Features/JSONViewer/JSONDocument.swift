import Foundation

/// A JSON response prepared for display: the text, its syntax tokens and line starts.
///
/// Tokenizing runs once, off the main thread. The viewer then colours only what is visible,
/// so a 5 MB body costs one linear scan, not millions of attribute runs in the text storage.
final class JSONDocument: Sendable, Identifiable {
    /// Syntax class of a token.
    enum TokenKind: UInt8, Sendable {
        case key, string, number, literal, punctuation, comment
    }

    /// A token as a UTF-16 range, packed small: a 5 MB body has around a million of them.
    struct Token: Sendable {
        let start: Int32
        let length: Int32
        let kind: TokenKind
    }

    /// A subtle type/size chip shown next to a line when "Show types & sizes" is enabled.
    struct LineTypeChip: Sendable, Hashable {
        let label: String
    }

    let id = UUID()
    let text: String
    /// UTF-16 length of `text`.
    let length: Int
    /// Tokens in ascending `start` order.
    let tokens: [Token]
    /// UTF-16 offset of the first character of each line.
    let lineStarts: [Int32]
    /// Inline notes keyed by line.
    let annotations: [Int: LineAnnotation]
    /// Time spent tokenizing, for the performance report.
    let tokenizeSeconds: Double
    /// JSON pointer → zero-based line, when the text was pretty-printed from a parsed body
    /// (live responses). Lets a validator finding scroll to and highlight its line.
    let pointerLines: [String: Int]

    var lineCount: Int { lineStarts.count }
    /// For a derived view (folded, filtered): the source document's line of each shown line,
    /// so the gutter keeps the body's own line numbers. Nil when lines are the body's own.
    let sourceLines: [Int]?
    /// The document this one was derived from (folding keeps the scroll position within it).
    let baseID: UUID
    /// Shown line → source line of a folded region's start, for the gutter's fold marks.
    let foldedLines: Set<Int>
    private let regionCache = RegionCache()
    private let typeChipCache = TypeChipCache()
    /// Preserved type chips for folded lines (so a folded array still shows `array · 12`).
    private let foldedLineChips: [Int: LineTypeChip]

    init(text: String, annotations: [LineAnnotation] = [], pointerLines: [String: Int] = [:],
         sourceLines: [Int]? = nil, baseID: UUID? = nil, foldedLines: Set<Int> = [],
         foldedLineChips: [Int: LineTypeChip] = [:]) {
        self.sourceLines = sourceLines
        self.foldedLines = foldedLines
        self.foldedLineChips = foldedLineChips
        let start = Date()
        let units = Array(text.utf16)
        let (tokens, lines) = JSONTokenizer.scan(units)
        self.text = text
        self.length = units.count
        self.tokens = tokens
        self.lineStarts = lines
        self.annotations = Dictionary(annotations.map { ($0.line, $0) }, uniquingKeysWith: { first, _ in first })
        self.tokenizeSeconds = Date().timeIntervalSince(start)
        self.pointerLines = pointerLines
        self.baseID = baseID ?? id
    }

    /// The body's own line number (1-based) of a shown line.
    func displayNumber(_ line: Int) -> Int { (sourceLines?[safe: line] ?? line) + 1 }

    /// Foldable regions: start line → end line of each object or array that spans lines.
    /// One pass over the punctuation tokens, cached.
    var foldRegions: [Int: Int] {
        regionCache.value(for: self)
    }

    /// Type and size chips keyed by shown line (`object · 4`, `array · 2`, `string`, `number`, `bool`, `null`).
    /// Computed lazily on first access in one linear pass over tokens.
    var typeChips: [Int: LineTypeChip] {
        typeChipCache.value(for: self)
    }

    fileprivate func computeTypeChips() -> [Int: LineTypeChip] {
        struct Container {
            let openLine: Int
            let isObject: Bool
            var count: Int
        }

        var chips: [Int: LineTypeChip] = foldedLineChips
        var stack: [Container] = []
        let units = Array(text.utf16)
        var lineIndex = 0

        for token in tokens {
            let offset = Int(token.start)
            while lineIndex + 1 < lineStarts.count, Int(lineStarts[lineIndex + 1]) <= offset {
                lineIndex += 1
            }
            if foldedLines.contains(lineIndex) { continue }

            switch token.kind {
            case .punctuation:
                guard offset < units.count else { continue }
                switch units[offset] {
                case 0x7B: // {
                    if let last = stack.indices.last, !stack[last].isObject {
                        stack[last].count += 1
                    }
                    stack.append(Container(openLine: lineIndex, isObject: true, count: 0))
                case 0x5B: // [
                    if let last = stack.indices.last, !stack[last].isObject {
                        stack[last].count += 1
                    }
                    stack.append(Container(openLine: lineIndex, isObject: false, count: 0))
                case 0x7D, 0x5D: // } or ]
                    if let closed = stack.popLast() {
                        let label = closed.isObject ? "object · \(closed.count)" : "array · \(closed.count)"
                        chips[closed.openLine] = LineTypeChip(label: label)
                    }
                default:
                    break
                }
            case .key:
                if let last = stack.indices.last, stack[last].isObject {
                    stack[last].count += 1
                }
            case .string:
                if let last = stack.indices.last, !stack[last].isObject {
                    stack[last].count += 1
                }
                if chips[lineIndex] == nil {
                    chips[lineIndex] = LineTypeChip(label: "string")
                }
            case .number:
                if let last = stack.indices.last, !stack[last].isObject {
                    stack[last].count += 1
                }
                if chips[lineIndex] == nil {
                    chips[lineIndex] = LineTypeChip(label: "number")
                }
            case .literal:
                if let last = stack.indices.last, !stack[last].isObject {
                    stack[last].count += 1
                }
                if chips[lineIndex] == nil {
                    let isNull = offset < units.count && units[offset] == 0x6E // 'n'
                    chips[lineIndex] = LineTypeChip(label: isNull ? "null" : "bool")
                }
            case .comment:
                break
            }
        }
        return chips
    }

    fileprivate func computeRegions() -> [Int: Int] {
        var regions: [Int: Int] = [:]
        var stack: [Int] = []
        let units = Array(text.utf16)
        var lineIndex = 0
        for token in tokens where token.kind == .punctuation {
            let offset = Int(token.start)
            while lineIndex + 1 < lineStarts.count, Int(lineStarts[lineIndex + 1]) <= offset { lineIndex += 1 }
            let unit = units[offset]
            switch unit {
            case 0x7B, 0x5B: stack.append(lineIndex)
            case 0x7D, 0x5D:
                if let open = stack.popLast(), lineIndex > open, regions[open] == nil { regions[open] = lineIndex }
            default: break
            }
        }
        return regions
    }

    /// Text of a line without its newline.
    func lineText(_ line: Int) -> String {
        let ns = text as NSString
        let start = Int(lineStarts[line])
        let end = line + 1 < lineStarts.count ? Int(lineStarts[line + 1]) - 1 : length
        return ns.substring(with: NSRange(location: start, length: max(0, end - start)))
    }

    /// This document with the regions starting at `folded` lines collapsed to one line
    /// (`"items": [ … ],`). Findings inside a fold mark its line. Built off the main actor.
    func folding(_ folded: Set<Int>) -> JSONDocument {
        let regions = foldRegions
        let active = folded.filter { regions[$0] != nil }
        guard !active.isEmpty else {
            return JSONDocument(text: text, annotations: Array(annotations.values), pointerLines: pointerLines,
                                sourceLines: sourceLines, baseID: baseID)
        }
        var lines: [String] = []
        var sources: [Int] = []
        var shownFolds: Set<Int> = []
        var foldedChips: [Int: LineTypeChip] = [:]
        var notes: [LineAnnotation] = []
        let sourceChips = typeChips
        var line = 0
        var sourceToShown: [Int: Int] = [:]
        while line < lineCount {
            let source = sourceLines?[safe: line] ?? line
            let shown = lines.count
            if active.contains(line), let end = regions[line] {
                let close = lineText(end).trimmingCharacters(in: .whitespaces)
                lines.append(lineText(line).replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression) + " … " + close)
                sources.append(source)
                shownFolds.insert(shown)
                if let chip = sourceChips[line] { foldedChips[shown] = chip }
                let inside = (line...end).compactMap { annotations[$0] }
                if let first = inside.first {
                    let kind: LineAnnotation.Kind = inside.contains { $0.kind == .mismatch } ? .mismatch : first.kind
                    notes.append(LineAnnotation(line: shown, kind: kind,
                                                note: inside.count == 1 ? first.note : String(localized: "\(inside.count) findings inside")))
                }
                for hidden in line...end { sourceToShown[hidden] = shown }
                line = end + 1
            } else {
                lines.append(lineText(line))
                sources.append(source)
                if let note = annotations[line] { notes.append(LineAnnotation(line: shown, kind: note.kind, note: note.note)) }
                sourceToShown[line] = shown
                line += 1
            }
        }
        let pointers = pointerLines.compactMapValues { sourceToShown[$0] }
        return JSONDocument(text: lines.joined(separator: "\n"), annotations: notes, pointerLines: pointers,
                            sourceLines: sources, baseID: baseID, foldedLines: shownFolds,
                            foldedLineChips: foldedChips)
    }

    /// Line of a JSON pointer, or of its nearest ancestor that has one.
    func line(forPointer pointer: String) -> Int? {
        var current = pointer
        while true {
            if let line = pointerLines[current] { return line }
            guard let slash = current.lastIndex(of: "/") else { return pointerLines[""] }
            current = String(current[..<slash])
        }
    }

    /// Builds a document off the main actor.
    static func make(text: String, annotations: [LineAnnotation] = []) async -> JSONDocument {
        await Task.detached(priority: .userInitiated) {
            JSONDocument(text: text, annotations: annotations)
        }.value
    }

    /// Index of the first token whose end is after `offset`.
    func firstToken(endingAfter offset: Int) -> Int {
        var low = 0
        var high = tokens.count
        while low < high {
            let mid = (low + high) / 2
            let token = tokens[mid]
            if Int(token.start + token.length) <= offset { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// Line index containing the UTF-16 `offset`.
    func line(containing offset: Int) -> Int {
        var low = 0
        var high = lineStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if Int(lineStarts[mid]) <= offset { low = mid } else { high = mid - 1 }
        }
        return max(0, low)
    }
}

/// Caches fold regions per document (computed on first use, off the main actor when the
/// caller is).
private final class RegionCache: @unchecked Sendable {
    private let lock = NSLock()
    private var regions: [Int: Int]?

    func value(for document: JSONDocument) -> [Int: Int] {
        lock.lock(); defer { lock.unlock() }
        if let regions { return regions }
        let computed = document.computeRegions()
        regions = computed
        return computed
    }
}

/// Caches line type/size chips per document (computed lazily only when the toggle is turned on).
private final class TypeChipCache: @unchecked Sendable {
    private let lock = NSLock()
    private var chips: [Int: JSONDocument.LineTypeChip]?

    func value(for document: JSONDocument) -> [Int: JSONDocument.LineTypeChip] {
        lock.lock(); defer { lock.unlock() }
        if let chips { return chips }
        let computed = document.computeTypeChips()
        chips = computed
        return computed
    }
}

/// Single-pass JSON scanner over UTF-16 code units. Tolerant: it never fails, so it also
/// colours partial bodies and the `//` ghost lines the viewer uses for missing fields.
enum JSONTokenizer {
    private static let quote: UInt16 = 0x22
    private static let backslash: UInt16 = 0x5C
    private static let newline: UInt16 = 0x0A
    private static let colon: UInt16 = 0x3A
    private static let slash: UInt16 = 0x2F

    static func scan(_ units: [UInt16]) -> ([JSONDocument.Token], [Int32]) {
        var tokens: [JSONDocument.Token] = []
        tokens.reserveCapacity(units.count / 6)
        var lines: [Int32] = [0]
        lines.reserveCapacity(units.count / 24)
        let count = units.count
        var index = 0

        units.withUnsafeBufferPointer { buffer in
            func push(_ start: Int, _ end: Int, _ kind: JSONDocument.TokenKind) {
                tokens.append(.init(start: Int32(start), length: Int32(end - start), kind: kind))
            }

            while index < count {
                let unit = buffer[index]
                switch unit {
                case newline:
                    lines.append(Int32(index + 1))
                    index += 1
                case 0x20, 0x09, 0x0D:
                    index += 1
                case quote:
                    let start = index
                    index += 1
                    while index < count {
                        let c = buffer[index]
                        if c == backslash { index += 2; continue }
                        if c == quote { index += 1; break }
                        if c == newline { break }
                        index += 1
                    }
                    index = min(index, count)
                    // A string followed by ':' is a key.
                    var look = index
                    while look < count, buffer[look] == 0x20 || buffer[look] == 0x09 { look += 1 }
                    push(start, index, look < count && buffer[look] == colon ? .key : .string)
                case 0x2D, 0x30...0x39:
                    let start = index
                    index += 1
                    while index < count {
                        let c = buffer[index]
                        let isNumberPart = (c >= 0x30 && c <= 0x39) || c == 0x2E || c == 0x65 || c == 0x45 || c == 0x2B || c == 0x2D
                        if !isNumberPart { break }
                        index += 1
                    }
                    push(start, index, .number)
                case 0x74, 0x66, 0x6E: // t f n
                    let start = index
                    while index < count, buffer[index] >= 0x61, buffer[index] <= 0x7A { index += 1 }
                    push(start, index, .literal)
                case 0x7B, 0x7D, 0x5B, 0x5D, 0x2C, colon:
                    push(index, index + 1, .punctuation)
                    index += 1
                case slash where index + 1 < count && buffer[index + 1] == slash:
                    let start = index
                    while index < count, buffer[index] != newline { index += 1 }
                    push(start, index, .comment)
                default:
                    index += 1
                }
            }
        }
        return (tokens, lines)
    }
}

extension JSONDocument {
    /// The text without ghost lines (`// "avatar" missing ...`), for copying: a body pasted
    /// elsewhere must be the JSON the server sent. JSON itself never has a line starting `//`.
    static func strippingGhostLines(_ text: String) -> String {
        guard text.contains("//") else { return text }
        return text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }
}
