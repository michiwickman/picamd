import Foundation

/// Document counts for the word count in the corner and the inspector's
/// Statistics section, computed in one go off the main actor (see
/// `ContentView.recomputeDerivedState`).
///
/// `words` counts what a reader sees, not the source: Markdown markers,
/// front matter, fenced code, math blocks and task-list boxes are left
/// out, so "**Trip** to Porto" is three words and a `---` rule none.
/// List numbers ("1.") and footnote labels ("[^1]") are not words either.
/// `characters` and `lines` describe the file as stored.
struct TextStats: Equatable, Sendable {
    var words = 0
    var characters = 0
    var lines = 0

    init() {}

    init(_ text: String) {
        self = Self.compute(text, isCancelled: { false })!
    }

    /// The counts, or nil once `isCancelled` reports true. It is checked
    /// between the full-document passes, so a pass that a newer edit has
    /// superseded stops early instead of running to the end.
    static func compute(_ text: String, isCancelled: () -> Bool) -> TextStats? {
        var stats = TextStats()
        guard !text.isEmpty else { return stats }
        let scan = MarkdownScan(text)
        (stats.characters, stats.lines) = charactersAndLines(in: scan.source as NSString)
        guard let words = visibleWordCount(in: scan, isCancelled: isCancelled) else { return nil }
        stats.words = words
        return stats
    }

    /// `String.count` and the number of lines. A Character can only hold
    /// more than one of the units below 0x300 or the common punctuation,
    /// symbols and Han characters as "\r\n"; only lines with anything else
    /// (combining marks, emoji, other scripts) go through the segmentation,
    /// which is slow and never joins text across a line feed.
    static func charactersAndLines(in ns: NSString) -> (characters: Int, lines: Int) {
        let n = ns.length
        var units = [unichar](repeating: 0, count: n)
        ns.getCharacters(&units, range: NSRange(location: 0, length: n))
        var characters = 0, lines = 1
        var lineStart = 0, pairs = 0
        var isPlain = true
        for i in 0...n {
            if i < n {
                switch units[i] {
                case 0..<0x300, 0x2010...0x2027, 0x2030...0x205E, 0x20A0...0x20BF, 0x4E00...0x9FFF: break
                default: isPlain = false
                }
                guard units[i] == 0x0A else { continue }
                lines += 1
                if i > 0, units[i - 1] == 0x0D { pairs += 1 }
            }
            let end = min(i + 1, n)
            characters += isPlain ? end - lineStart
                : ns.substring(with: NSRange(location: lineStart, length: end - lineStart)).count
                    + (end - lineStart >= 2 && units[end - 1] == 0x0A && units[end - 2] == 0x0D ? 1 : 0)
            lineStart = end
            isPlain = true
        }
        return (characters - pairs, lines)
    }

    /// `- [ ] ` / `1. [x] ` boxes: rendered as checkboxes, so "[x]" is
    /// not a word.
    private static let taskMarker = try! NSRegularExpression(
        pattern: #"^[ \t]*(?:[-*+]|\d+[.)])[ \t]+\[[ xX]\](?=[ \t]|$)"#,
        options: [.anchorsMatchLines]
    )

    /// `1. ` / `2) ` ordered-list numbers (also inside quotes): drawn as
    /// list numbering, but "1." holds a digit and would count as a word.
    /// CommonMark allows at most nine digits.
    private static let orderedListMarker = try! NSRegularExpression(
        pattern: #"^[ \t]*(?:>[ \t]?)*[ \t]*\d{1,9}[.)](?=[ \t]|$)"#,
        options: [.anchorsMatchLines]
    )

    /// Footnote references `[^1]` and definition labels `[^1]:`: markup
    /// around a label, not words of the text.
    private static let footnoteLabel = try! NSRegularExpression(
        pattern: #"\[\^[^\]\s]+\]:?"#
    )

    /// Words of the text the editor shows when the caret is elsewhere.
    ///
    /// Built on `DocumentSearch.visibleText`, which already drops heading
    /// hashes, emphasis/code/math delimiters, quote markers and link URLs
    /// with the highlighter's own patterns. It keeps fenced code, math
    /// blocks and front matter verbatim (search must find text in them),
    /// so those regions are blanked here. A word is a run of non-space
    /// characters with at least one letter or digit: list bullets, table
    /// pipes and rules are runs of punctuation and do not count.
    ///
    /// Callers run it debounced and off the main actor.
    static func visibleWordCount(in source: String) -> Int {
        visibleWordCount(in: MarkdownScan(source), isCancelled: { false })!
    }

    /// As above; nil once `isCancelled` reports true between passes.
    private static func visibleWordCount(in scan: MarkdownScan, isCancelled: () -> Bool) -> Int? {
        guard scan.length > 0 else { return 0 }
        let full = NSRange(location: 0, length: scan.length)
        var skipped = [Bool](repeating: false, count: scan.length)
        func skip(_ matches: [NSTextCheckingResult]) {
            for m in matches {
                for i in m.range.location..<NSMaxRange(m.range) { skipped[i] = true }
            }
        }
        skip(scan.matches(MarkdownRegexes.frontmatter, at: [0]))
        skip(scan.matches(MarkdownRegexes.fencedCode, at: scan.fences))
        skip(scan.matches(MarkdownRegexes.mathBlock, at: scan.math))
        if isCancelled() { return nil }
        for regex in [taskMarker, orderedListMarker] {
            skip(regex.matches(in: scan.source, range: full))
            if isCancelled() { return nil }
        }
        skip(scan.matches(footnoteLabel, at: scan.offsets(of: "[")[0]))

        let visible = DocumentSearch.visibleText(in: scan)
        if isCancelled() { return nil }
        let text = visible.text as NSString
        var units = [unichar](repeating: 0, count: text.length)
        text.getCharacters(&units, range: NSRange(location: 0, length: text.length))
        var count = 0
        var tokenHasContent = false
        for (index, unit) in units.enumerated() {
            if skipped[visible.map[index]] || CharacterClass.isSpace(unit) {
                if tokenHasContent { count += 1 }
                tokenHasContent = false
            } else if CharacterClass.isAlphanumeric(unit) || (0xD800...0xDFFF).contains(unit) {
                // Half of a surrogate pair: letters outside the BMP and
                // emoji. Count them as content.
                tokenHasContent = true
            }
        }
        return tokenHasContent ? count + 1 : count
    }

    /// 1-based line numbers for ascending UTF-16 `offsets`, in one pass.
    static func lineNumbers(at offsets: [Int], in text: String) -> [Int] {
        var result: [Int] = []
        result.reserveCapacity(offsets.count)
        var line = 1
        var position = 0
        var iterator = text.utf16.makeIterator()
        for offset in offsets {
            while position < offset, let unit = iterator.next() {
                if unit == 0x0A { line += 1 }
                position += 1
            }
            result.append(line)
        }
        return result
    }
}
