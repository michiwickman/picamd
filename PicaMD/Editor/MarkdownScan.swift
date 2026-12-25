import Foundation

extension String {
    /// Same UTF-16 text. Not `==`: that compares canonical equivalence, so
    /// it takes "ä" and "a" + combining diaeresis for the same text (their
    /// bytes in the file differ), and on the strings a text storage hands
    /// out it normalises character by character: 85 ms for 1 MB, on every
    /// keystroke, where this needs none for the same or a longer string.
    func isIdentical(to other: String) -> Bool {
        (self as NSString).isEqual(to: other)
    }
}

/// Where in a Markdown source the line-level constructs can start, from
/// one pass over its UTF-16 units.
///
/// The document-wide patterns in `MarkdownRegexes` all begin with a fixed
/// character, most of them at a line start. Letting the regex engine look
/// for that start in every character of the document, once per pattern,
/// was the main cost of an edit in a long file. `matches(_:at:)` tries a
/// pattern only at its candidates and returns exactly what
/// `NSRegularExpression.matches` returns over the whole text
/// (`MarkdownScanTests` compares the two on random documents).
struct MarkdownScan {
    let source: String
    let length: Int

    /// Line starts followed by the pattern's first character.
    private(set) var fences: [Int] = []
    private(set) var math: [Int] = []
    private(set) var headings: [Int] = []
    private(set) var quotes: [Int] = []
    /// Line starts followed by blanks and the pattern's first character.
    private(set) var bullets: [Int] = []
    private(set) var images: [Int] = []
    /// Lines whose first character that is not white space is a pipe.
    private(set) var pipes: [Int] = []

    init(_ source: String) {
        // Contiguous UTF-16: the regex engine reads the string at random
        // offsets, once per candidate.
        let ns = source as NSString
        let count = ns.length
        length = count
        var units = [unichar](repeating: 0, count: count)
        ns.getCharacters(&units, range: NSRange(location: 0, length: count))
        self.source = CFStringGetCharactersPtr(ns) == nil
            ? NSString(characters: units, length: count) as String : source

        var lineStart = 0
        // 0: at the line start, 1: behind blanks, 2: behind other white
        // space (only a table row may start there), 3: inside the line.
        var state = 0
        units.withUnsafeBufferPointer { units in
            for i in 0..<count {
                let unit = units[i]
                if Self.isLineTerminator(unit) {
                    lineStart = i + 1
                    state = 0
                    continue
                }
                if state == 3 { continue }
                switch unit {
                case 0x20, 0x09:
                    if state == 0 { state = 1 }
                    continue
                case 0x7C: pipes.append(lineStart)
                case 0x60, 0x7E: if state == 0 { fences.append(i) }
                case 0x24: if state == 0 { math.append(i) }
                case 0x23: if state == 0 { headings.append(i) }
                case 0x3E: if state == 0 { quotes.append(i) }
                case 0x2D, 0x2A, 0x2B: if state <= 1 { bullets.append(lineStart) }
                case 0x21: if state <= 1 { images.append(lineStart) }
                case 0x80...:
                    if CharacterClass.isSpace(unit) { state = 2; continue }
                default: break
                }
                state = 3
            }
        }
    }

    /// What `^` in multi-line mode treats as the end of a line.
    private static func isLineTerminator(_ unit: unichar) -> Bool {
        (0x0A...0x0D).contains(unit) || unit == 0x85 || unit == 0x2028 || unit == 0x2029
    }

    /// The offsets of each of `units` in the source, ascending: the
    /// candidates of the inline patterns.
    func offsets(of units: String) -> [[Int]] {
        var slot = [UInt8](repeating: 0, count: 128)
        for (i, unit) in units.utf16.enumerated() { slot[Int(unit)] = UInt8(i + 1) }
        var result = [[Int]](repeating: [], count: units.utf16.count)
        let ns = source as NSString
        guard let text = CFStringGetCharactersPtr(ns) else {
            for i in 0..<length where ns.character(at: i) < 128 && slot[Int(ns.character(at: i))] > 0 {
                result[Int(slot[Int(ns.character(at: i))]) - 1].append(i)
            }
            return result
        }
        for i in 0..<length where text[i] < 128 && slot[Int(text[i])] > 0 {
            result[Int(slot[Int(text[i])]) - 1].append(i)
        }
        return result
    }

    /// The matches of `regex` in the source, given every place one can
    /// start in ascending order: leftmost first, not overlapping.
    func matches(_ regex: NSRegularExpression, at candidates: [Int]) -> [NSTextCheckingResult] {
        var results: [NSTextCheckingResult] = []
        var end = 0
        for start in candidates where start >= end {
            // Transparent bounds: a lookbehind sees the text before `start`.
            guard let match = regex.firstMatch(in: source, options: [.anchored, .withTransparentBounds],
                                               range: NSRange(location: start, length: length - start))
            else { continue }
            results.append(match)
            end = NSMaxRange(match.range)
        }
        return results
    }
}

extension NSRange {
    /// The same characters as ascending ranges that don't overlap.
    static func union(_ ranges: [NSRange]) -> [NSRange] {
        var result: [NSRange] = []
        for range in ranges.sorted(by: { $0.location < $1.location }) {
            if let last = result.last, range.location <= NSMaxRange(last) {
                result[result.count - 1] = NSUnionRange(last, range)
            } else {
                result.append(range)
            }
        }
        return result
    }

    /// Whether the range starts in one of `ranges`, which are ascending
    /// and don't overlap (the matches of one pattern, or `union`).
    func startsInside(ascending ranges: [NSRange]) -> Bool {
        var low = 0, high = ranges.count
        while low < high {
            let middle = (low + high) / 2
            if ranges[middle].location <= location { low = middle + 1 } else { high = middle }
        }
        return low > 0 && NSLocationInRange(location, ranges[low - 1])
    }
}

/// White space, letters and digits of the Basic Multilingual Plane as
/// bitmaps: asking a `CharacterSet` for every character of a document was
/// most of the time a word count took.
enum CharacterClass {
    private static let spaces = [UInt8](CharacterSet.whitespacesAndNewlines.bitmapRepresentation.prefix(8192))
    private static let alphanumerics = [UInt8](CharacterSet.alphanumerics.bitmapRepresentation.prefix(8192))

    static func isSpace(_ unit: unichar) -> Bool { contains(unit, in: spaces) }
    static func isAlphanumeric(_ unit: unichar) -> Bool { contains(unit, in: alphanumerics) }

    private static func contains(_ unit: unichar, in bitmap: [UInt8]) -> Bool {
        bitmap[Int(unit >> 3)] & (1 << (unit & 7)) != 0
    }
}
