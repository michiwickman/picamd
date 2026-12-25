import XCTest
import AppKit
@testable import PicaMD

/// `MarkdownScan` tries each pattern only where it can start. It has to
/// find exactly what the pattern finds over the whole text.
final class MarkdownScanTests: XCTestCase {

    /// Repeatable random numbers (SplitMix64).
    private struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private static let pieces = [
        "\n", "\n", "\n", "\n\n", "\r\n", "\r", "\u{85}", "\u{2028}", "\u{0B}", "\u{0C}", " ", "\t", "\u{A0}",
        "a", "Wort ", "ä", "a\u{308}", "👨‍👩‍👧", "🇩🇪", "漢字", "“x”", "– ", "1. ", "|", "| a | b |", "|---|:-:|", "---",
        "---\n", "title: x\n", "# ", "## ", "#", "- ", "* ", "+ ", "- [ ] ", "- [x] ", "```", "```\n",
        "```mermaid\n", "~~~\n", "$$", "$$\n", "$", "**", "*", "__", "_", "***", "~~", "==", "`", "``", "!",
        "![a](b)", "[t](u)", "[", "]", "[^1]", "[^1]: ", "> ", "<b>", "\\", "=",
    ]

    private func eachRandomDocument(_ body: (String) -> Void) {
        var random = Random(state: 27)
        for _ in 0..<3_000 {
            var text = Bool.random(using: &random) ? "" : "---\n"
            for _ in 0..<Int.random(in: 0...40, using: &random) {
                text += Self.pieces.randomElement(using: &random)!
            }
            body(text)
        }
    }

    func testCandidatesFindWhatThePatternFinds() {
        eachRandomDocument { text in
            let scan = MarkdownScan(text)
            let offsets = scan.offsets(of: "*_~=`$![")
            let emphasis = (offsets[0] + offsets[1]).sorted()
            let cases: [(NSRegularExpression, [Int])] = [
                (MarkdownRegexes.fencedCode, scan.fences), (MarkdownRegexes.mermaidFence, scan.fences),
                (MarkdownRegexes.mathBlock, scan.math), (MarkdownRegexes.heading, scan.headings),
                (MarkdownRegexes.blockquote, scan.quotes), (MarkdownRegexes.blockImage, scan.images),
                (MarkdownRegexes.frontmatter, [0]),
                (MarkdownRegexes.bold, emphasis), (MarkdownRegexes.italic, emphasis),
                (MarkdownRegexes.strikethrough, offsets[2]), (MarkdownRegexes.highlight, offsets[3]),
                (MarkdownRegexes.inlineCode, offsets[4]), (MarkdownRegexes.mathInline, offsets[5]),
                (MarkdownRegexes.link, (offsets[6] + offsets[7]).sorted()),
            ]
            let full = NSRange(location: 0, length: (text as NSString).length)
            for (regex, candidates) in cases {
                XCTAssertEqual(scan.matches(regex, at: candidates).map(\.range),
                               regex.matches(in: text, range: full).map(\.range),
                               "\(regex.pattern) in \(text.debugDescription)")
            }
        }
    }

    func testCharacterAndLineCountsMatchTheString() {
        eachRandomDocument { text in
            let counts = TextStats.charactersAndLines(in: text as NSString)
            XCTAssertEqual(counts.characters, text.count, text.debugDescription)
            XCTAssertEqual(counts.lines, text.utf16.filter { $0 == 0x0A }.count + 1, text.debugDescription)
        }
    }

    func testIdenticalIsLiteral() {
        XCTAssertEqual("ä", "a\u{308}", "precondition: Swift compares canonical equivalence")
        XCTAssertFalse("ä".isIdentical(to: "a\u{308}"))
        XCTAssertTrue("a\u{308}".isIdentical(to: "a\u{308}"))
    }
}

/// A highlight pass writes only what changed: every write costs the
/// layout of the text around it.
@MainActor
final class HighlightWriteTests: XCTestCase {

    private final class EditLog: NSObject, NSTextStorageDelegate {
        var ranges: [NSRange] = []

        func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                         range editedRange: NSRange, changeInLength delta: Int) {
            ranges.append(editedRange)
        }
    }

    /// The ranges the storage reports as edited while `body` runs.
    private func edits(of storage: NSTextStorage, _ body: () -> Void) -> [NSRange] {
        let log = EditLog()
        storage.delegate = log
        body()
        storage.delegate = nil
        return log.ranges
    }

    private let document = "---\ntitle: x\n---\n\n# Titel\n\n"
        + (0..<300).map { "Absatz \($0) mit **fettem** Text, ⌘ und 👍.\n\n> Zitat \($0)\n\n- [ ] Aufgabe \($0)\n\n" }.joined()

    func testARepeatedPassWritesNothing() {
        let storage = NSTextStorage(string: document)
        let highlighter = SyntaxHighlighter()
        let cursor = NSRange(location: 60, length: 0)
        highlighter.highlight(textStorage: storage, isDark: false, cursorRange: cursor)
        XCTAssertEqual(edits(of: storage) {
            highlighter.highlight(textStorage: storage, isDark: false, cursorRange: cursor)
        }, [])
    }

    func testACaretMoveTouchesOnlyTheMarkupItLeavesAndEnters() throws {
        let storage = NSTextStorage(string: document)
        let highlighter = SyntaxHighlighter()
        let text = document as NSString
        let first = text.range(of: "**fettem**", range: NSRange(location: 8_000, length: 500))
        let second = text.range(of: "**fettem**", range: NSRange(location: NSMaxRange(first), length: 500))
        highlighter.highlight(textStorage: storage, isDark: false, cursorRange: NSRange(location: first.location + 3, length: 0))
        let changed = edits(of: storage) {
            highlighter.highlight(textStorage: storage, isDark: false,
                                  cursorRange: NSRange(location: second.location + 3, length: 0),
                                  viewportRange: NSRange(location: 5_000, length: 6_000))
        }
        let touched = try XCTUnwrap(changed.first)
        XCTAssertEqual(changed.reduce(touched, NSUnionRange), NSUnionRange(first, second))
    }

    /// The document binding gets the same text in Swift's own storage;
    /// what UTF-8 can't hold must not be replaced on the way.
    func testNativeTextIsTheTextOfTheView() throws {
        let view = PicaMDTextView(frame: .zero)
        for text in ["", "\u{FEFF}Gru\u{308}ße\r\n\0a\rb\u{2028}😀\u{FFFF}"] {
            view.string = text
            XCTAssertTrue(view.nativeDocumentText.isIdentical(to: text))
        }
        let halfPair = NSString(characters: [0x61, 0xD83D, 0x62], length: 3) as String
        view.string = halfPair
        XCTAssertEqual(Array(view.nativeDocumentText.utf16).count, 3)
        XCTAssertTrue(view.nativeDocumentText.isIdentical(to: view.string))
        view.insertText("x", replacementRange: NSRange(location: 0, length: 3))
        XCTAssertEqual(view.nativeDocumentText, "x", "an edit must drop the copy")
    }
}
