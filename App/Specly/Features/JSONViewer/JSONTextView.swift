import AppKit

/// Read-only JSON viewer on TextKit 1.
///
/// Why TextKit 1: non-contiguous layout plus layout-manager temporary attributes let the view
/// colour only the visible range. The text storage holds one attribute run for the whole body,
/// so loading 5 MB is a single `setAttributedString`, and scrolling colours a screenful at a time.
final class JSONTextView: NSTextView {
    /// A fold mark in the gutter.
    enum FoldMark { case none, open, folded }
    /// Fold keys: ⌥⌘← fold, ⌥⌘→ unfold (the caret's object or array), with ⇧ for all.
    enum FoldCommand { case fold, unfold, foldAll, unfoldAll }

    private(set) var document: JSONDocument?
    /// The gutter's mark for a shown line.
    var foldMark: (Int) -> FoldMark = { _ in .none }
    var onToggleFold: (Int) -> Void = { _ in }
    var onFoldCommand: (FoldCommand, Int) -> Void = { _, _ in }
    /// ⇧⌘F while the viewer has focus: open the JSONPath filter.
    var onFilterShortcut: () -> Void = {}
    /// "Save as Variable…" on a value's context menu, with its JSON pointer. Nil: no such item.
    var onSaveAsVariable: ((String) -> Void)?
    /// Shows compact type and size chips (`object · 4`, `array · 2`, `string`, `number`) after each line.
    var showsTypeChips: Bool = false {
        didSet {
            if oldValue != showsTypeChips { needsDisplay = true }
        }
    }
    /// UTF-16 ranges already coloured. Temporary attributes persist, so each range is coloured once.
    private var coloured = IndexSet()

    private static let codeFont = Typo.nsCode()
    private static let noteFont = Typo.nsUI(size: 11, weight: .semibold)
    /// Notes that cut their line's text in this pass, see `draw(_:)`.
    private var coveredNotes: [(label: NSAttributedString, lineRect: NSRect, tone: AdaptiveColor, soft: AdaptiveColor)] = []
    /// Under this width a cut note says nothing.
    private static let minNoteWidth: CGFloat = 48
    private static let chipFont = Typo.nsDigits(size: 10, weight: .medium)

    /// Makes a scroll view holding a configured viewer and line-number ruler.
    static func makeScrollView() -> NSScrollView {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        layout.allowsNonContiguousLayout = true
        layout.backgroundLayoutEnabled = true
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = false
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)

        let textView = JSONTextView(frame: .zero, textContainer: container)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        // A response is code: no Writing Tools affordance beside it.
        if #available(macOS 15.0, *) { textView.writingToolsBehavior = .none }
        textView.allowsUndo = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isHorizontallyResizable = true
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.font = codeFont
        textView.drawsBackground = true
        textView.backgroundColor = Palette.codeBackground.nsColor
        textView.textColor = Palette.ink.nsColor
        textView.selectedTextAttributes = [.backgroundColor: NSColor.selectedTextBackgroundColor]
        textView.setAccessibilityLabel("Response body")

        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = Palette.codeBackground.nsColor
        scroll.borderType = .noBorder
        scroll.clipsToBounds = true

        let ruler = LineNumberRuler(textView: textView)
        scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true

        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            textView, selector: #selector(visibleRangeChanged),
            name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        return scroll
    }

    /// Shows a document. Cheap for any size: one attribute run, colouring happens on draw.
    func show(_ document: JSONDocument) {
        guard document.id != self.document?.id else { return }
        // The same body folded or unfolded keeps its place.
        let keepPlace = document.baseID == self.document?.baseID
        let origin = enclosingScrollView?.contentView.bounds.origin ?? .zero
        self.document = document
        coloured = IndexSet()
        let attributed = NSAttributedString(string: document.text, attributes: [
            .font: Self.codeFont,
            .foregroundColor: Palette.ink.nsColor,
        ])
        textStorage?.setAttributedString(attributed)
        scroll(keepPlace ? origin : .zero)
        (enclosingScrollView?.verticalRulerView as? LineNumberRuler)?.documentChanged()
        colourVisibleRange()
        needsDisplay = true
    }

    @objc private func visibleRangeChanged() {
        colourVisibleRange()
        enclosingScrollView?.verticalRulerView?.needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        colourVisibleRange()
    }

    /// Range of characters currently on screen, padded by a screen above and below.
    func visibleCharacterRange(padding: CGFloat = 1) -> NSRange {
        guard let layoutManager, let textContainer, let scroll = enclosingScrollView else { return NSRange() }
        var rect = scroll.contentView.bounds
        rect.origin.y -= rect.height * padding
        rect.size.height += rect.height * padding * 2
        rect.origin.x = 0
        rect.size.width = .greatestFiniteMagnitude / 4
        let glyphs = layoutManager.glyphRange(forBoundingRectWithoutAdditionalLayout: rect, in: textContainer)
        return layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
    }

    private func colourVisibleRange() {
        guard let document, let layoutManager else { return }
        let visible = visibleCharacterRange()
        guard visible.length > 0, let range = Range(visible) else { return }
        if coloured.contains(integersIn: range) { return }

        // Colour only the parts not done yet; scrolling by a few lines touches a few lines.
        let missing = IndexSet(integersIn: range).subtracting(coloured)
        let colours = Self.colours
        for gap in missing.rangeView {
            var index = document.firstToken(endingAfter: gap.lowerBound)
            while index < document.tokens.count {
                let token = document.tokens[index]
                let start = Int(token.start)
                if start >= gap.upperBound { break }
                layoutManager.addTemporaryAttribute(
                    .foregroundColor, value: colours[Int(token.kind.rawValue)],
                    forCharacterRange: NSRange(location: start, length: Int(token.length)))
                index += 1
            }
        }
        coloured.insert(integersIn: range)
    }

    private static let colours: [NSColor] = [
        Palette.jsonKey.nsColor,
        Palette.jsonString.nsColor,
        Palette.jsonNumber.nsColor,
        Palette.jsonLiteral.nsColor,
        Palette.jsonPunctuation.nsColor,
        Palette.bad.nsColor,
    ]

    // MARK: Save as variable

    /// The JSON pointer of the member or item on the line under a point: the deepest pointer that
    /// starts on that line of the pretty body. Nil for the raw body and filter results (no pointers).
    func pointer(at point: NSPoint) -> String? {
        guard let document, !document.pointerLines.isEmpty, document.lineCount > 0 else { return nil }
        let index = characterIndexForInsertion(at: point)
        var line = 0
        var low = 0, high = document.lineCount - 1
        while low <= high {
            let mid = (low + high) / 2
            if Int(document.lineStarts[mid]) <= index { line = mid; low = mid + 1 } else { high = mid - 1 }
        }
        let source = document.sourceLines?[safe: line] ?? line
        return document.pointerLines.filter { $0.value == source && !$0.key.isEmpty }
            .max { $0.key.count < $1.key.count }?.key
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        if onSaveAsVariable != nil, let pointer = pointer(at: convert(event.locationInWindow, from: nil)) {
            let item = NSMenuItem(title: String(localized: "Save as Variable…"), action: #selector(saveAsVariable(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = pointer
            menu.insertItem(.separator(), at: 0)
            menu.insertItem(item, at: 0)
        }
        return menu
    }

    @objc private func saveAsVariable(_ sender: NSMenuItem) {
        guard let pointer = sender.representedObject as? String else { return }
        onSaveAsVariable?(pointer)
    }

    // MARK: Folding keys (View menu)

    @objc func foldJSON(_ sender: Any?) { onFoldCommand(.fold, caretLine) }
    @objc func unfoldJSON(_ sender: Any?) { onFoldCommand(.unfold, caretLine) }
    @objc func foldAllJSON(_ sender: Any?) { onFoldCommand(.foldAll, caretLine) }
    @objc func unfoldAllJSON(_ sender: Any?) { onFoldCommand(.unfoldAll, caretLine) }
    @objc func filterResponse(_ sender: Any?) { onFilterShortcut() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "f" {
            onFilterShortcut()
            return true
        }
        guard flags.contains([.command, .option]) else { return super.performKeyEquivalent(with: event) }
        let all = flags.contains(.shift)
        switch event.specialKey {
        case .leftArrow?: onFoldCommand(all ? .foldAll : .fold, caretLine); return true
        case .rightArrow?: onFoldCommand(all ? .unfoldAll : .unfold, caretLine); return true
        default: return super.performKeyEquivalent(with: event)
        }
    }

    /// The shown line holding the caret (the first visible line when nothing is selected).
    var caretLine: Int {
        guard let document else { return 0 }
        let location = selectedRange().location
        if location == 0, selectedRange().length == 0 { return document.line(containing: visibleCharacterRange(padding: 0).location) }
        return document.line(containing: min(location, max(0, document.length - 1)))
    }

    // MARK: Copy

    /// Copies the selection without ghost lines.
    override func copy(_ sender: Any?) {
        let ranges = selectedRanges.map(\.rangeValue).filter { $0.length > 0 }
        guard !ranges.isEmpty, let string = textStorage?.string as NSString? else { return super.copy(sender) }
        let text = ranges.map { string.substring(with: $0) }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(JSONDocument.strippingGhostLines(text), forType: .string)
    }

    // MARK: Inline spec annotations & optional type/size chips

    /// Text is drawn after `drawBackground(in:)`, so a note that cuts its line is drawn here, over the text.
    override func draw(_ dirtyRect: NSRect) {
        coveredNotes.removeAll()
        super.draw(dirtyRect)
        for (label, lineRect, tone, soft) in coveredNotes {
            let size = label.size()
            let ellipsis = NSAttributedString(string: "…", attributes: [
                .font: font ?? Self.noteFont,
                .foregroundColor: tone.nsColor,
            ])
            let dots = ellipsis.size()
            let noteX = max(lineRect.minX + 12, lineRect.maxX - 12 - ceil(size.width))
            let patchX = noteX - 10 - ceil(dots.width)
            let patch = NSRect(x: patchX, y: lineRect.minY, width: lineRect.maxX - patchX, height: lineRect.height)
            Palette.codeBackground.nsColor.setFill()
            patch.fill()
            soft.nsColor.setFill()
            patch.fill()
            ellipsis.draw(at: NSPoint(x: patchX, y: lineRect.minY + (lineRect.height - dots.height) / 2))
            label.draw(with: NSRect(x: noteX, y: lineRect.minY + (lineRect.height - size.height) / 2,
                                    width: lineRect.maxX - 12 - noteX, height: size.height),
                       options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }

    private func noteLabel(_ note: LineAnnotation, tone: AdaptiveColor) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        return NSAttributedString(string: note.note, attributes: [
            .font: Self.noteFont,
            .foregroundColor: tone.nsColor,
            .paragraphStyle: paragraph,
        ])
    }

    /// Whether the line is one Specly added (`// "avatar" missing (required by spec)`), not part of the body.
    private func isComment(line: Int) -> Bool {
        guard let document else { return false }
        let start = Int(document.lineStarts[line])
        let end = line + 1 < document.lineCount ? Int(document.lineStarts[line + 1]) : document.length
        let text = string as NSString
        guard start < end, end <= text.length else { return false }
        return text.substring(with: NSRange(location: start, length: end - start)).drop { $0 == " " }.hasPrefix("//")
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let document, let layoutManager else { return }
        let hasAnnotations = !document.annotations.isEmpty
        let chips = showsTypeChips ? document.typeChips : [:]
        guard hasAnnotations || !chips.isEmpty else { return }

        let visible = visibleCharacterRange(padding: 0)
        let firstLine = document.line(containing: visible.location)
        let lastLine = document.line(containing: visible.location + visible.length)
        guard firstLine <= lastLine else { return }

        for line in firstLine...lastLine {
            let note = document.annotations[line]
            let chip = chips[line]
            guard note != nil || chip != nil else { continue }
            let charIndex = Int(document.lineStarts[line])
            guard charIndex < document.length else { continue }
            let glyph = layoutManager.glyphIndexForCharacter(at: glyphSafeIndex(charIndex, length: document.length))
            var lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            lineRect.origin.y += textContainerOrigin.y
            lineRect.origin.x = visibleRect.minX
            lineRect.size.width = visibleRect.width
            guard lineRect.intersects(rect) else { continue }

            var rightLimitX = lineRect.maxX - 12

            if let note {
                let tone = note.kind == .warning ? Palette.warn : Palette.bad
                let soft = note.kind == .warning ? Palette.warnSoft : Palette.badSoft
                soft.nsColor.setFill()
                lineRect.fill()
                tone.nsColor.setFill()
                NSRect(x: lineRect.minX, y: lineRect.minY, width: 3, height: lineRect.height).fill()

                let label = noteLabel(note, tone: tone)
                let size = label.size()
                let textEnd = textContainerOrigin.x + layoutManager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil).maxX
                let room = lineRect.maxX - 12 - max(textEnd + 10, lineRect.minX + 12)
                if room < ceil(size.width), isComment(line: line) {
                    // The note wins over a `// "avatar" missing` line: `draw(_:)` puts it on top of the text.
                    coveredNotes.append((label, lineRect, tone, soft))
                } else {
                    // A value is never covered: its note is cut when the pane is narrow, and left out when only a
                    // few letters would fit (the tint still marks the line, the strip has the text).
                    let width = min(ceil(size.width), room)
                    if width >= min(ceil(size.width), Self.minNoteWidth) {
                        let noteX = lineRect.maxX - 12 - width
                        label.draw(with: NSRect(x: noteX, y: lineRect.minY + (lineRect.height - size.height) / 2, width: width, height: size.height),
                                   options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
                        rightLimitX = noteX - 10
                    }
                }
            }

            if let chip {
                let usedRect = layoutManager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
                let chipAttr = NSAttributedString(string: chip.label, attributes: [
                    .font: Self.chipFont,
                    .foregroundColor: Palette.muted.nsColor,
                ])
                let textSize = chipAttr.size()
                let padX: CGFloat = 5
                let pillWidth = ceil(textSize.width) + padX * 2
                let pillHeight = min(lineRect.height - 2, ceil(textSize.height) + 2)
                let pillX = textContainerOrigin.x + usedRect.maxX + 10
                if pillX + pillWidth <= rightLimitX {
                    let pillRect = NSRect(
                        x: pillX,
                        y: lineRect.minY + (lineRect.height - pillHeight) / 2,
                        width: pillWidth,
                        height: pillHeight
                    )
                    let path = NSBezierPath(roundedRect: pillRect, xRadius: Radius.xs, yRadius: Radius.xs)
                    Palette.selection.nsColor.withAlphaComponent(0.75).setFill()
                    path.fill()
                    Palette.line.nsColor.withAlphaComponent(0.7).setStroke()
                    path.lineWidth = 0.5
                    path.stroke()
                    chipAttr.draw(at: NSPoint(
                        x: pillRect.minX + padX,
                        y: pillRect.minY + (pillRect.height - textSize.height) / 2
                    ))
                }
            }
        }
    }

    private func glyphSafeIndex(_ charIndex: Int, length: Int) -> Int {
        max(0, min(charIndex, max(0, length - 1)))
    }

    /// Scrolls so the given line is in the upper third of the view.
    func reveal(line: Int) {
        guard let document, line < document.lineCount, let layoutManager else { return }
        let glyph = layoutManager.glyphIndexForCharacter(at: Int(document.lineStarts[line]))
        let rect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let height = enclosingScrollView?.contentView.bounds.height ?? 0
        scroll(NSPoint(x: 0, y: max(0, rect.minY - height / 3)))
    }
}
