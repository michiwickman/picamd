import Foundation

/// Pure text-transformation primitives for the editor's keyboard
/// shortcuts. They take an immutable `(text, selection)` input and
/// return the new state, so they're trivially unit-testable without
/// any AppKit dependency.
enum MarkdownEdits {

    /// Result of an edit operation applied to a text+selection state.
    struct Result: Equatable {
        let text: String
        let selection: NSRange
    }

    // MARK: - Heading level

    /// Apply heading level `level` (0 = paragraph, 1...6 = H1...H6) to
    /// the line(s) covered by `selection`. If a line already has that
    /// level it is toggled off (becomes paragraph). Mixed selections
    /// uniformly take the new level.
    static func setHeading(level: Int, in text: String, selection: NSRange) -> Result {
        precondition((0...6).contains(level), "Heading level must be 0...6")
        let nsString = text as NSString
        let lines = lineRanges(covering: selection, in: nsString)
        guard !lines.isEmpty else { return Result(text: text, selection: selection) }

        // Uniform toggle: if every covered line is already at `level`,
        // toggle them all to paragraph.
        let allAtLevel = lines.allSatisfy { detectedHeadingLevel(of: nsString.substring(with: $0)) == level }
        let targetLevel = allAtLevel ? 0 : level

        // Each line keeps its own line break, whatever it is: deciding by
        // `hasSuffix("\n")` dropped CRLF breaks, because "\r\n" is one
        // Character and never ends in "\n".
        let marker = targetLevel == 0 ? "" : String(repeating: "#", count: targetLevel) + " "
        let result = applying(lines.map {
            ($0, marker + stripHeadingMarker(from: nsString.substring(with: $0)))
        }, to: nsString)
        // Compute new selection — keep it on the same logical lines.
        // Simplest approximation: collapse to the start of the first
        // affected line, length 0.
        return Result(text: result, selection: clamp(NSRange(location: lines[0].location, length: 0), in: result))
    }

    /// Detect the existing heading level of a single line of source.
    /// Returns 0 if the line is a paragraph.
    static func detectedHeadingLevel(of line: String) -> Int {
        let hashes = line.prefix { $0 == "#" }.count
        // Must be followed by a space
        return (1...6).contains(hashes) && line.dropFirst(hashes).first == " " ? hashes : 0
    }

    /// Strip leading `#`s and the single space after them. A line break
    /// at the end is kept as it is.
    static func stripHeadingMarker(from line: String) -> String {
        let level = detectedHeadingLevel(of: line)
        return level > 0 ? String(line.dropFirst(level + 1)) : line
    }

    // MARK: - Move line

    static func moveLine(direction: MoveDirection, in text: String, selection: NSRange) -> Result {
        let nsString = text as NSString
        let lines = lineRanges(covering: selection, in: nsString)
        guard let firstLine = lines.first, let lastLine = lines.last else {
            return Result(text: text, selection: selection)
        }
        let block = NSRange(location: firstLine.location, length: NSMaxRange(lastLine) - firstLine.location)

        // Moving means swapping the block with the line above or below.
        let upper: NSRange, lower: NSRange
        switch direction {
        case .up:
            guard block.location > 0 else { return Result(text: text, selection: selection) }
            upper = nsString.lineRange(for: NSRange(location: block.location - 1, length: 0))
            lower = block
        case .down:
            guard NSMaxRange(block) < nsString.length else { return Result(text: text, selection: selection) }
            upper = block
            lower = nsString.lineRange(for: NSRange(location: NSMaxRange(block), length: 0))
        }
        // Line breaks are compared as UTF-16, not with `hasSuffix("\n")`:
        // "\r\n" is one Character, so a CRLF line never "ends in \n" and
        // the old checks added a bare "\n" behind it.
        let first = splitLineBreak(nsString.substring(with: upper))
        let second = splitLineBreak(nsString.substring(with: lower))
        // The last line of the document has no break of its own; it takes
        // the one of the line it swaps with, which then ends the document
        // without one.
        let newFirst = second.body + (second.lineBreak.isEmpty ? first.lineBreak : second.lineBreak)
        let newSecond = first.body + (second.lineBreak.isEmpty ? "" : first.lineBreak)
        let result = nsString.replacingCharacters(in: NSUnionRange(upper, lower), with: newFirst + newSecond)
        let location = direction == .up
            ? max(0, selection.location - upper.length)
            : selection.location + (newFirst as NSString).length
        return Result(text: result,
                      selection: clamp(NSRange(location: location, length: selection.length), in: result))
    }

    enum MoveDirection { case up, down }

    // MARK: - Duplicate line / selection

    static func duplicate(in text: String, selection: NSRange) -> Result {
        let nsString = text as NSString
        // Without a selection the current line, else the selection inline;
        // the copy goes right after it.
        let source = selection.length == 0 ? nsString.lineRange(for: selection) : selection
        var copy = nsString.substring(with: source)
        // The document's last line has no break to repeat: the copy is
        // preceded by the document's own break so the two stay distinct
        // lines and CRLF stays CRLF.
        if selection.length == 0, splitLineBreak(copy).lineBreak.isEmpty {
            copy = documentLineBreak(in: nsString) + copy
        }
        let result = nsString.replacingCharacters(in: NSRange(location: NSMaxRange(source), length: 0), with: copy)
        // Same column on the duplicated line, or the end of the duplicated
        // selection. UTF-16 lengths, like every NSRange: `count` counts
        // "\r\n" (and an emoji) as one.
        let cursor = NSRange(location: NSMaxRange(selection) + (copy as NSString).length, length: 0)
        return Result(text: result, selection: clamp(cursor, in: result))
    }

    // MARK: - Select line

    static func selectLine(in text: String, selection: NSRange) -> Result {
        let nsString = text as NSString
        let lines = lineRanges(covering: selection, in: nsString)
        guard let first = lines.first, let last = lines.last else {
            return Result(text: text, selection: selection)
        }
        let combined = NSRange(location: first.location,
                               length: NSMaxRange(last) - first.location)
        return Result(text: text, selection: combined)
    }

    // MARK: - Auto-pair

    private static let closingCharacters: [Character: Character] =
        ["(": ")", "[": "]", "{": "}", "\"": "\"", "'": "'", "`": "`"]

    /// Pairs an opening bracket, quote or backtick with the matching close
    /// char. Returns the result of the auto-pair if the
    /// input is a known opening character; otherwise nil so the caller
    /// can fall through to default insertion.
    static func autoPair(input: String, in text: String, selection: NSRange) -> Result? {
        guard input.count == 1, let ch = input.first, let close = closingCharacters[ch] else { return nil }
        if selection.length == 0, !shouldAutoPair(ch, in: text, at: selection.location) {
            return nil
        }
        // Wrap the selection; without one the cursor lands between the pair.
        let nsString = text as NSString
        let inner = nsString.substring(with: selection)
        return Result(text: nsString.replacingCharacters(in: selection, with: "\(ch)\(inner)\(close)"),
                      selection: NSRange(location: selection.location + 1, length: selection.length))
    }

    /// Whether typing `ch` at `location` (no selection) should insert
    /// the closing half too. Pairing only makes sense where a new span
    /// starts:
    ///   - never right before a word (`(|word` stays `(word`);
    ///   - `'` / `"` / `` ` `` not right after a letter or digit — that's
    ///     an apostrophe (`don't`, `geht's`) or the end of a span;
    ///   - `` ` `` not after another backtick, so typing a ``` fence gives
    ///     exactly three backticks.
    static func shouldAutoPair(_ ch: Character, in text: String, at location: Int) -> Bool {
        let ns = text as NSString
        guard location >= 0, location <= ns.length else { return false }
        let next: Character? = location < ns.length
            ? ns.substring(with: NSRange(location: location, length: 1)).first : nil
        let prev: Character? = location > 0
            ? ns.substring(with: NSRange(location: location - 1, length: 1)).first : nil
        if let next, next.isLetter || next.isNumber || next == "_" { return false }
        switch ch {
        case "'", "\"":
            if let prev, prev.isLetter || prev.isNumber || prev == ch { return false }
        case "`":
            if let prev, prev.isLetter || prev.isNumber || prev == "`" { return false }
        default:
            break
        }
        return true
    }

    /// The only characters `smartPunctuation(after:in:selection:)` can
    /// rewrite after. Anything else is left alone without looking at the
    /// document.
    static func isSmartPunctuationTrigger(_ input: String) -> Bool {
        input == "-" || input == "." || input == "\"" || input == "'"
    }

    /// Whether smart punctuation may rewrite text at `location`. Markdown
    /// syntax is made of the very characters it replaces, so stay out of
    /// code, frontmatter and HTML, and away from lines that are only
    /// dashes / pipes / colons (`---` rules and frontmatter fences,
    /// `|---|` table separators) — the old behaviour turned those into
    /// em-dashes.
    static func smartPunctuationAllowed(in text: String, at location: Int) -> Bool {
        let ns = text as NSString
        guard location > 0, location <= ns.length else { return false }
        let lineRange = ns.lineRange(for: NSRange(location: location - 1, length: 0))
        let linePrefix = ns.substring(with: NSRange(location: lineRange.location,
                                                    length: location - lineRange.location))
        let trimmed = linePrefix.trimmingCharacters(in: .whitespaces)
        // Only-structural line so far: `---`, `|--`, `:--`, `- ` bullets.
        if trimmed.allSatisfy({ "-|:–—".contains($0) }) { return false }
        // Inside an inline code span: odd number of backticks before us.
        if linePrefix.filter({ $0 == "`" }).count % 2 == 1 { return false }
        // Inside an HTML tag / comment (`<a href="…">`, `<!-- … -->`).
        if let lt = linePrefix.lastIndex(of: "<"), !linePrefix[lt...].contains(">") { return false }
        // Inside a link destination `](…`.
        if let open = linePrefix.range(of: "](", options: .backwards),
           !linePrefix[open.upperBound...].contains(")") { return false }
        // Fenced code block or frontmatter: count fences above the line.
        let before = ns.substring(to: lineRange.location)
        var inFence = false
        var inFrontmatter = before.hasPrefix("---\n") || before.hasPrefix("---\r\n")
        var lineIndex = 0
        before.enumerateLines { line, _ in
            let t = line.trimmingCharacters(in: .whitespaces)
            if inFrontmatter && lineIndex > 0 && t == "---" { inFrontmatter = false }
            if t.hasPrefix("```") || t.hasPrefix("~~~") { inFence.toggle() }
            lineIndex += 1
        }
        return !inFence && !inFrontmatter
    }

    /// If the cursor is right before `close` (e.g. `)` typed when the
    /// next char is `)`), returns a result that just hops the cursor
    /// forward instead of inserting a duplicate close char.
    static func autoSkip(closing input: String, in text: String, selection: NSRange) -> Result? {
        let nsString = text as NSString
        guard input.count == 1, ")]}\"'`".contains(input),
              selection.length == 0, selection.location < nsString.length,
              nsString.substring(with: NSRange(location: selection.location, length: 1)) == input
        else { return nil }
        return Result(text: text, selection: NSRange(location: selection.location + 1, length: 0))
    }

    // MARK: - Smart punctuation

    /// Looks at the just-inserted character at `selection.location - 1`
    /// (assuming the input was already inserted into `text`) and rewrites
    /// it according to smart-punctuation rules. Returns nil if no rewrite
    /// applies.
    ///
    /// Rules:
    /// - `--` → `–` (en-dash)
    /// - `–-` → `—` (em-dash) — i.e. typing a third hyphen after en-dash
    /// - `...` → `…`
    /// - `"` → `"` or `"` based on context (open vs close)
    /// - `'` → `'` or `'` based on context
    static func smartPunctuation(after input: String, in text: String, selection: NSRange) -> Result? {
        guard input.count == 1 else { return nil }
        let nsString = text as NSString
        let cursor = selection.location
        guard cursor >= 1, cursor <= nsString.length else { return nil }

        /// The character `offset` places in front of the cursor.
        func back(_ offset: Int) -> Character? {
            cursor >= offset ? nsString.substring(with: NSRange(location: cursor - offset, length: 1)).first : nil
        }
        guard back(1) == input.first else { return nil }
        /// The last `length` characters replaced by one.
        func rewrite(_ length: Int, to replacement: String) -> Result {
            let range = NSRange(location: cursor - length, length: length)
            return Result(text: nsString.replacingCharacters(in: range, with: replacement),
                          selection: NSRange(location: range.location + 1, length: 0))
        }

        let previous = back(2)
        let opensQuote = previous.map { $0.isWhitespace || "([{".contains($0) } ?? true
        switch input {
        case "-" where previous == "-": return rewrite(2, to: "–")
        case "-" where previous == "–": return rewrite(2, to: "—")
        case "." where previous == "." && back(3) == ".": return rewrite(3, to: "…")
        case "\"": return rewrite(1, to: opensQuote ? "“" : "”")
        // Between letters it is an apostrophe: the closing form too.
        case "'": return rewrite(1, to: opensQuote ? "‘" : "’")
        default: return nil
        }
    }

    // MARK: - Helpers

    private static func lineRanges(covering selection: NSRange, in nsString: NSString) -> [NSRange] {
        guard nsString.length > 0 else { return [] }
        let startLine = nsString.lineRange(for: NSRange(location: min(selection.location, nsString.length), length: 0))
        let endLoc = max(selection.location, NSMaxRange(selection) - 1)
        let endLine = nsString.lineRange(for: NSRange(location: min(endLoc, nsString.length - 1), length: 0))
        var ranges: [NSRange] = []
        var loc = startLine.location
        while loc <= endLine.location {
            let line = nsString.lineRange(for: NSRange(location: loc, length: 0))
            ranges.append(line)
            loc = NSMaxRange(line)
            if loc >= nsString.length { break }
        }
        return ranges
    }

    /// A line and its line break ("\r\n", "\n", "\r" or none), split by
    /// UTF-16 so a CRLF pair is recognised as one break.
    static func splitLineBreak(_ line: String) -> (body: String, lineBreak: String) {
        let ns = line as NSString
        let n = ns.length
        if n >= 2, ns.character(at: n - 2) == 0x0D, ns.character(at: n - 1) == 0x0A {
            return (ns.substring(to: n - 2), "\r\n")
        }
        if n >= 1, ns.character(at: n - 1) == 0x0A || ns.character(at: n - 1) == 0x0D {
            return (ns.substring(to: n - 1), ns.substring(from: n - 1))
        }
        return (line, "")
    }

    /// The break the document's first line ends with, "\n" if it has none.
    static func documentLineBreak(in ns: NSString) -> String {
        var start = 0, end = 0, contentsEnd = 0
        ns.getLineStart(&start, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: 0, length: 0))
        return end > contentsEnd ? ns.substring(with: NSRange(location: contentsEnd, length: end - contentsEnd)) : "\n"
    }

    static func clamp(_ range: NSRange, in text: String) -> NSRange {
        let total = (text as NSString).length
        let location = max(0, min(range.location, total))
        let length = max(0, min(range.length, total - location))
        return NSRange(location: location, length: length)
    }
}
