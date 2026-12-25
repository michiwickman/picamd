import Foundation

/// One ATX heading discovered in the source.
struct DocumentHeading: Identifiable, Equatable, Sendable {
    let id: Int            // monotonic per-doc index, used for List diffing
    let level: Int         // 1...6
    let text: String       // heading text without the leading `#`s and the space
    let lineRange: NSRange // range of the entire heading line in the source
    let titleLocation: Int // character location of the first letter of the title
}

/// Extracts ATX-style headings (`# Title`) from a Markdown source. Lines
/// inside fenced code blocks are skipped so `# Comment` inside a Bash
/// snippet doesn't end up in the outline.
enum HeadingExtractor {

    /// Every character a pattern of `DocumentSearch.visibleText` or an
    /// HTML tag starts with.
    private static let markup = Set("<>#*_`$[!~=-".utf16)
    private static let htmlTagRegex = try! NSRegularExpression(pattern: "</?[a-zA-Z][^>]*>")

    /// Strip Markdown and HTML markup from a heading title so the outline
    /// shows the text as the editor renders it: `# **Bold** <u>x</u>`
    /// becomes "Bold x". Uses the editor's own concealment rules, so
    /// `snake_case` or `a * b` stay intact (every `_`/`*` used to be
    /// deleted), and no longer compiles nine regexes per heading on
    /// every keystroke.
    static func plainText(from source: String) -> String {
        // Most titles have no markup at all.
        guard source.utf16.contains(where: { markup.contains($0) }) else {
            return source.trimmingCharacters(in: .whitespaces)
        }
        let range = NSRange(location: 0, length: (source as NSString).length)
        let withoutTags = htmlTagRegex.stringByReplacingMatches(in: source, range: range, withTemplate: "")
        return DocumentSearch.visibleText(from: withoutTags).text
            .trimmingCharacters(in: .whitespaces)
    }

    static func extract(from source: String) -> [DocumentHeading] {
        let scan = MarkdownScan(source)
        let ns = scan.source as NSString
        // A `# comment` in a code block or in the YAML front matter is
        // not a heading.
        let code = scan.matches(MarkdownRegexes.fencedCode, at: scan.fences).map(\.range)
        let body = Frontmatter.fenceRegex
            .firstMatch(in: scan.source, range: NSRange(location: 0, length: scan.length))
            .map { NSMaxRange($0.range) } ?? 0
        return scan.matches(MarkdownRegexes.heading, at: scan.headings)
            .filter { $0.range.location >= body && !$0.range.startsInside(ascending: code) }
            .enumerated().map { id, match in
                let title = match.range(at: 3)
                return DocumentHeading(
                    id: id,
                    level: match.range(at: 1).length,
                    // The text the outline shows, not raw `**Bold**` or
                    // `<u>tag</u>`.
                    text: plainText(from: ns.substring(with: title).trimmingCharacters(in: .whitespaces)),
                    // The whole line, so click-to-jump can scroll to it.
                    lineRange: ns.lineRange(for: NSRange(location: match.range.location, length: 0)),
                    titleLocation: title.location)
            }
    }
}
