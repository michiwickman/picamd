import Foundation

enum BlockKind: Hashable, Sendable {
    case table
    case image
    case mathBlock
    case mermaid
}

struct ExtractedBlock: Hashable, Sendable {
    let range: NSRange         // in markdown source
    let kind: BlockKind
    let payload: String        // raw markdown content (used to render)

    /// Without the payload: two blocks of a document never share a range,
    /// and hashing every table's text cost more than looking it up.
    func hash(into hasher: inout Hasher) {
        hasher.combine(range.location)
        hasher.combine(range.length)
        hasher.combine(kind)
    }
}

/// Everything the editor derives from the text alone on an edit: the
/// blocks drawn as overlays, the task items, and the ranges the inline
/// patterns must leave alone. One value, so the highlighter, the overlay
/// managers and the reflow classifier work from the same scan.
struct MarkdownStructure {
    let code: [NSRange]
    let math: [NSRange]
    let frontmatter: [NSRange]
    let blocks: [ExtractedBlock]
    let tasks: [TaskListMatch]
    /// Balanced `<details>…</details>` ranges, an outer one before those
    /// inside it.
    let details: [NSRange]

    /// Code fences and math blocks: a `- [ ]` line in there is no task,
    /// a `# line` no heading.
    let codeAndMath: [NSRange]

    init(_ source: String) {
        let scan = MarkdownScan(source)
        code = scan.matches(MarkdownRegexes.fencedCode, at: scan.fences).map(\.range)
        math = scan.matches(MarkdownRegexes.mathBlock, at: scan.math).map(\.range)
        codeAndMath = NSRange.union(code + math)
        frontmatter = MarkdownRegexes.frontmatter
            .firstMatch(in: scan.source, range: NSRange(location: 0, length: scan.length))
            .map { [$0.range] } ?? []
        blocks = BlockExtractor.blocks(in: scan, code: code, math: math)
        tasks = CheckboxOverlayManager.taskMatches(in: scan)
        details = Self.details(in: scan)
    }

    private static func details(in scan: MarkdownScan) -> [NSRange] {
        let ns = scan.source as NSString
        func isTag(_ tag: String, at location: Int) -> Bool {
            let length = tag.utf16.count
            return location + length <= scan.length
                && ns.substring(with: NSRange(location: location, length: length)).lowercased() == tag
        }
        var openings: [Int] = []
        var ranges: [NSRange] = []
        for location in scan.offsets(of: "<")[0] {
            if isTag("<details>", at: location) {
                openings.append(location)
            } else if isTag("</details>", at: location), let start = openings.popLast() {
                ranges.append(NSRange(location: start, length: location + "</details>".count - start))
            }
        }
        return ranges.sorted { ($0.length, -$0.location) > ($1.length, -$1.location) }
    }
}

enum BlockExtractor {
    static func extract(from source: String) -> [ExtractedBlock] {
        MarkdownStructure(source).blocks
    }

    /// Tables / math / images inside a code fence are NOT overlay blocks:
    /// otherwise a literal example inside ```markdown … ``` would be
    /// rendered (F4). Mermaid blocks are code fences themselves.
    fileprivate static func blocks(in scan: MarkdownScan, code: [NSRange], math: [NSRange]) -> [ExtractedBlock] {
        let ns = scan.source as NSString
        func block(_ range: NSRange, _ kind: BlockKind) -> ExtractedBlock {
            ExtractedBlock(range: range, kind: kind, payload: ns.substring(with: range))
        }
        let candidates = tables(in: scan).map { block($0, .table) }
            + math.map { block($0, .mathBlock) }
            + scan.matches(MarkdownRegexes.blockImage, at: scan.images).map { block($0.range, .image) }
        let mermaid = scan.matches(MarkdownRegexes.mermaidFence, at: scan.fences)
            .map { block($0.range, .mermaid) }
        return (candidates.filter { !$0.range.startsInside(ascending: code) } + mermaid)
            .sorted { $0.range.location < $1.range.location }
    }

    /// Contiguous lines that start and end with `|`, the second one being
    /// a separator row. Without the last row's line break, so the block
    /// doesn't include the next paragraph break.
    private static func tables(in scan: MarkdownScan) -> [NSRange] {
        let ns = scan.source as NSString
        func line(at location: Int) -> (range: NSRange, text: String) {
            let range = ns.lineRange(for: NSRange(location: location, length: 0))
            return (range, ns.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        func isRow(_ text: String) -> Bool { text.hasPrefix("|") && text.hasSuffix("|") }

        var results: [NSRange] = []
        var end = 0
        for start in scan.pipes where start >= end {
            let header = line(at: start)
            guard isRow(header.text), header.text.count > 1, NSMaxRange(header.range) < scan.length else { continue }
            let separator = line(at: NSMaxRange(header.range))
            guard isSeparatorLine(separator.text) else { continue }
            end = NSMaxRange(separator.range)
            while end < scan.length {
                let row = line(at: end)
                guard isRow(row.text) else { break }
                end = NSMaxRange(row.range)
            }
            let last = ns.character(at: end - 1) == 0x0A ? end - 1 : end
            results.append(NSRange(location: header.range.location, length: last - header.range.location))
        }
        return results
    }

    private static func isSeparatorLine(_ line: String) -> Bool {
        // Line of the form `|:---|:--:|---:|` or similar
        let cleaned = line.trimmingCharacters(in: CharacterSet(charactersIn: "| \t"))
        guard !cleaned.isEmpty else { return false }
        let parts = line
            .split(separator: "|", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard !parts.isEmpty else { return false }
        for p in parts {
            // Must be `:?-{2,}:?`
            let s = String(p)
            guard !s.isEmpty else { return false }
            var i = s.startIndex
            if s[i] == ":" { i = s.index(after: i) }
            guard i < s.endIndex, s[i] == "-" else { return false }
            while i < s.endIndex, s[i] == "-" { i = s.index(after: i) }
            if i < s.endIndex, s[i] == ":" { i = s.index(after: i) }
            if i != s.endIndex { return false }
        }
        return true
    }
}

extension ExtractedBlock {
    /// Parse a table block into rows of cells with optional column alignments.
    func parseTable() -> (alignments: [TableAlignment?], headers: [String], rows: [[String]])? {
        guard kind == .table else { return nil }
        // `components(separatedBy: .newlines)`, not `split(separator: "\n")`:
        // in Swift "\r\n" is a SINGLE Character, so splitting on "\n" never
        // fires for a CRLF document — the whole table collapsed into one
        // line, the `lines.count >= 2` guard below failed, and every table in
        // a CRLF file rendered as an empty box. Splitting by scalar yields an
        // empty element between \r and \n, which the filter removes.
        let lines = payload
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard lines.count >= 2 else { return nil }

        let headers = parseRow(lines[0])
        let aligns = parseAlignmentRow(lines[1])
        let rows = lines.dropFirst(2).map { parseRow($0) }
        return (aligns, headers, rows)
    }

    /// The cells as they are drawn — see `TableRowScanner.displayText`.
    private func parseRow(_ line: String) -> [String] {
        let ns = line as NSString
        return TableRowScanner.cellRanges(in: ns).map {
            TableRowScanner.displayText(ns.substring(with: $0))
        }
    }

    private func parseAlignmentRow(_ line: String) -> [TableAlignment?] {
        let ns = line as NSString
        return TableRowScanner.cellRanges(in: ns).map { r -> TableAlignment? in
            let trimmed = ns.substring(with: r)
            let starts = trimmed.hasPrefix(":")
            let ends = trimmed.hasSuffix(":")
            switch (starts, ends) {
            case (true, true): return .center
            case (true, false): return .left
            case (false, true): return .right
            case (false, false): return nil
            }
        }
    }
}

enum TableAlignment {
    case left, center, right
}

/// One table cell together with where its text lives in the document.
///
/// `parseTable()` throws the offsets away, which is fine for drawing but makes
/// editing a single cell impossible — you cannot replace text you cannot
/// locate. `contentRange` is the trimmed content span, so an empty cell has
/// length 0 and still yields a valid insertion point.
struct TableCell {
    let text: String
    /// Absolute range in the document's text storage.
    let contentRange: NSRange
}

/// Splits a pipe-table row into cell content ranges.
///
/// Deliberately one implementation shared by measuring, drawing, hit-testing
/// and editing: a second, subtly different splitter would let the rendered
/// grid and the edited source disagree about which cell is which.
///
/// Handles what a naive `split(separator: "|")` does not: `\|` is a literal
/// pipe, and a pipe inside a `` `code span` `` does not start a new cell.
/// Either would otherwise manufacture a phantom column — and since the column
/// count is now the max over all rows, one stray pipe widens the whole grid.
enum TableRowScanner {

    /// Content ranges of each cell, relative to `line`, with surrounding
    /// whitespace already trimmed off.
    static func cellRanges(in line: NSString) -> [NSRange] {
        let length = line.length
        guard length > 0 else { return [] }

        // Strip one leading and one trailing bare pipe, as the format allows.
        var start = 0
        var end = length
        if line.character(at: 0) == pipe { start = 1 }
        if end > start, line.character(at: end - 1) == pipe {
            // Only if it is not escaped: `\|` at the end is content.
            let precedingBackslashes = countBackslashes(before: end - 1, in: line, notBefore: start)
            if precedingBackslashes % 2 == 0 { end -= 1 }
        }
        guard start <= end else { return [] }

        var ranges: [NSRange] = []
        var cellStart = start
        var inCode = false
        var i = start
        while i < end {
            let ch = line.character(at: i)
            if ch == backslash {
                i += 2          // escaped character — consume both
                continue
            }
            if ch == backtick {
                inCode.toggle()
                i += 1
                continue
            }
            if ch == pipe, !inCode {
                ranges.append(trimmed(NSRange(location: cellStart, length: i - cellStart), in: line))
                cellStart = i + 1
            }
            i += 1
        }
        ranges.append(trimmed(NSRange(location: cellStart, length: max(0, end - cellStart)), in: line))
        return ranges
    }

    /// A cell's source as it is drawn. GFM resolves `\|` at table level,
    /// before any inline parsing and so inside code spans too: the cell
    /// `` `M8\|M10` `` shows the code `M8|M10`. Only the drawn text loses
    /// the backslash; `parseTableCells()` keeps the source for editing.
    static func displayText(_ cellSource: String) -> String {
        cellSource.replacingOccurrences(of: "\\|", with: "|")
    }

    // MARK: -

    private static let pipe: unichar = 0x7C          // |
    private static let backslash: unichar = 0x5C     // \
    private static let backtick: unichar = 0x60      // `
    private static let space: unichar = 0x20
    private static let tab: unichar = 0x09

    private static func countBackslashes(before index: Int, in line: NSString,
                                         notBefore lowerBound: Int) -> Int {
        var n = 0
        var i = index - 1
        while i >= lowerBound, line.character(at: i) == backslash {
            n += 1
            i -= 1
        }
        return n
    }

    private static func trimmed(_ range: NSRange, in line: NSString) -> NSRange {
        var start = range.location
        var end = range.location + range.length
        while start < end, isBlank(line.character(at: start)) { start += 1 }
        while end > start, isBlank(line.character(at: end - 1)) { end -= 1 }
        return NSRange(location: start, length: end - start)
    }

    private static func isBlank(_ c: unichar) -> Bool {
        c == space || c == tab
    }
}

extension ExtractedBlock {
    /// Like `parseTable()`, but every cell carries its absolute range in the
    /// document so a single cell can be replaced in place.
    ///
    /// Lines are walked with `NSString.lineRange` rather than by splitting the
    /// payload, because the offsets have to survive CRLF documents and any
    /// leading indentation.
    func parseTableCells() -> (alignments: [TableAlignment?],
                               header: [TableCell],
                               rows: [[TableCell]])? {
        guard kind == .table else { return nil }
        let ns = payload as NSString
        guard ns.length > 0 else { return nil }

        var lineRanges: [NSRange] = []
        var i = 0
        while i < ns.length {
            var start = 0, end = 0, contentsEnd = 0
            ns.getLineStart(&start, end: &end, contentsEnd: &contentsEnd,
                            for: NSRange(location: i, length: 0))
            if contentsEnd > start { lineRanges.append(NSRange(location: start,
                                                                length: contentsEnd - start)) }
            if end == start { break }
            i = end
        }
        guard lineRanges.count >= 2 else { return nil }

        func cells(of lineRange: NSRange) -> [TableCell] {
            let lineText = ns.substring(with: lineRange) as NSString
            // The scanner works on a trimmed line, so record the shift.
            // Trailing blanks go too, as in `parseTable`: behind the closing
            // pipe they hid it from the scanner, which then reported an
            // extra empty column that the drawn table does not have.
            var lead = 0
            while lead < lineText.length,
                  lineText.character(at: lead) == 0x20 || lineText.character(at: lead) == 0x09 {
                lead += 1
            }
            var end = lineText.length
            while end > lead,
                  lineText.character(at: end - 1) == 0x20 || lineText.character(at: end - 1) == 0x09 {
                end -= 1
            }
            let body = lineText.substring(with: NSRange(location: lead, length: end - lead)) as NSString
            return TableRowScanner.cellRanges(in: body).map { r in
                TableCell(
                    text: body.substring(with: r),
                    contentRange: NSRange(location: range.location + lineRange.location + lead + r.location,
                                          length: r.length)
                )
            }
        }

        let header = cells(of: lineRanges[0])
        let alignments = cells(of: lineRanges[1]).map { cell -> TableAlignment? in
            let t = cell.text
            switch (t.hasPrefix(":"), t.hasSuffix(":")) {
            case (true, true): return .center
            case (true, false): return .left
            case (false, true): return .right
            case (false, false): return nil
            }
        }
        let rows = lineRanges.dropFirst(2).map { cells(of: $0) }
        return (alignments, header, rows)
    }
}
