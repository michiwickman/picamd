import XCTest
import AppKit
@testable import PicaMD

/// Bytes on disk → document window → bytes on disk. Opening and saving
/// must not change a file, and an edit must change only the bytes it is
/// about, whatever encoding, line breaks or odd characters the file has.
///
/// `TextFileEncodingTests` covers the decoder on its own; this goes through
/// NSDocument, SwiftUI's binding, the text view and its undo. Expected
/// bytes are built from the fixture's bytes, never with the app's encoder.
@MainActor
final class DocumentRoundTripTests: XCTestCase {

    private enum Layout: CaseIterable {
        case utf8, utf8BOM, utf16LE, utf16BE

        var mark: [UInt8] {
            switch self {
            case .utf8: return []
            case .utf8BOM: return [0xEF, 0xBB, 0xBF]
            case .utf16LE: return [0xFF, 0xFE]
            case .utf16BE: return [0xFE, 0xFF]
            }
        }

        func bytes(_ text: String) -> [UInt8] {
            switch self {
            case .utf8, .utf8BOM: return Array(text.utf8)
            case .utf16LE: return text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
            case .utf16BE: return text.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
            }
        }
    }

    /// Texts a careless read, compare or write would normalise.
    private static let texts: [(name: String, text: String)] = [
        ("LF", "# Titel\n\nText\n"),
        ("CRLF", "# Titel\r\n\r\nText\r\n"),
        ("mixed line breaks", "a\r\nb\nc\rd\r\r\ne\n\r"),
        ("single CR", "a\rb"),
        ("only a CR", "\r"),
        ("no final line break", "a\nb"),
        ("blank lines and trailing spaces", "\n\n  a  \n\t\n\n"),
        ("NUL", "a\0b\n\0"),
        ("U+FEFF in the text", "a\u{FEFF}b\n\u{FEFF}c\n"),
        ("U+FEFF at the end", "a\n\u{FEFF}"),
        ("decomposed umlauts", "Gru\u{308}ße, A\u{308}rger, Grüße\n"),
        ("combining mark after a line break", "a\n\u{301}b\r\n\u{308}c\n"),
        ("emoji", "👩‍👩‍👧 🇩🇪 👍🏽 😀\n"),
        ("U+2028, U+2029, U+0085", "a\u{2028}b\u{2029}c\u{85}d\n"),
        ("noncharacters", "\u{FFFF}a\u{FFFE}\n"),
        ("front matter", "---\ntitle:   Öl  # Notiz\ntags: [a,b]\n---\n\n# Öl\n"),
        ("table, checkbox, code", "| A | B |\n|---|---|\n| 1 | 2 |\n\n- [ ] a\n\n```swift\nlet a = 1\n```\n"),
    ]

    private var hosted: HostedDocument?
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PicaMDRoundTrip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        hosted?.close()
        hosted = nil
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func open(_ bytes: [UInt8]) throws -> (doc: HostedDocument, url: URL) {
        hosted?.close()
        hosted = nil
        let url = directory.appendingPathComponent("\(UUID().uuidString).md")
        try Data(bytes).write(to: url)
        let doc = try HostedDocument.open(url, in: self)
        hosted = doc
        return (doc, url)
    }

    private func savedBytes(_ doc: HostedDocument, _ url: URL) throws -> [UInt8] {
        let saved = expectation(description: "save")
        var failure: Error?
        doc.document.save(to: url, ofType: try XCTUnwrap(doc.document.fileType),
                          for: .saveOperation) { error in
            failure = error
            saved.fulfill()
        }
        wait(for: [saved], timeout: 10)
        if let failure { throw failure }
        return [UInt8](try Data(contentsOf: url))
    }

    /// One user edit in an undo group of its own. The automatic group per
    /// event is off: the host closes it at a run loop turn of its choosing.
    private func edit(_ doc: HostedDocument, _ body: () -> Void) {
        doc.undoManager.groupsByEvent = false
        doc.undoManager.beginUndoGrouping()
        body()
        doc.undoManager.endUndoGrouping()
        HostedDocument.spin(0.1)
    }

    private func undo(_ doc: HostedDocument) {
        XCTAssertTrue(doc.undoManager.canUndo)
        doc.undoManager.undo()
        HostedDocument.spin(0.1)
    }

    private func firstSubview<V: NSView>(_ type: V.Type, in view: NSView) -> V? {
        for sub in view.subviews {
            if let match = sub as? V { return match }
            if let match = firstSubview(type, in: sub) { return match }
        }
        return nil
    }

    /// A readable message instead of two byte arrays.
    private func assertBytes(_ actual: [UInt8], _ expected: [UInt8], _ what: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        guard actual != expected else { return }
        let at = zip(actual, expected).enumerated().first { $0.element.0 != $0.element.1 }?.offset
            ?? min(actual.count, expected.count)
        func around(_ bytes: [UInt8]) -> String {
            bytes[max(0, at - 4)..<min(bytes.count, at + 8)]
                .map { String(format: "%02X", $0) }.joined(separator: " ")
        }
        XCTFail("\(what): \(actual.count) instead of \(expected.count) bytes, first difference at \(at): "
                + "[\(around(actual))] instead of [\(around(expected))]", file: file, line: line)
    }

    // MARK: - Open and save

    /// Every text in every encoding, without a window.
    func testReadingAndWritingKeepsEveryByte() throws {
        for layout in Layout.allCases {
            for (name, text) in Self.texts + [("empty", "")] {
                let bytes = layout.mark + layout.bytes(text)
                let decoded = try XCTUnwrap(TextFileEncoding.decode(Data(bytes)), "\(layout), \(name)")
                XCTAssertEqual(Array(decoded.text.utf16), Array(text.utf16), "\(layout), \(name)")
                let saved = MarkdownDocument.encodedForSave(
                    decoded.text, encoding: TextFileEncodingBox(decoded.encoding))
                assertBytes([UInt8](saved.data), bytes, "\(layout), \(name)")
                XCTAssertNil(saved.convertedFrom, "\(layout), \(name)")
            }
        }
    }

    func testOpeningAndSavingKeepsEveryByte() throws {
        for (name, text) in Self.texts + [("empty", "")] {
            let bytes = Array(text.utf8)
            let (doc, url) = try open(bytes)
            assertBytes(try savedBytes(doc, url), bytes, name)
        }
    }

    func testOpeningAndSavingKeepsEveryByteInOtherEncodings() throws {
        let text = "\u{FEFF}# Gru\u{308}ße\r\n\0a\rb\n\u{2028}😀"
        for layout in Layout.allCases where layout != .utf8 {
            let bytes = layout.mark + layout.bytes(text)
            let (doc, url) = try open(bytes)
            assertBytes(try savedBytes(doc, url), bytes, "\(layout)")
        }
        // Windows 1252: "Grüße €", CRLF, a lone CR, no final line break.
        let ansi: [UInt8] = Array("Gr".utf8) + [0xFC, 0xDF] + Array("e ".utf8) + [0x80, 0x0D, 0x0A, 0x61, 0x0D, 0x62]
        let (doc, url) = try open(ansi)
        assertBytes(try savedBytes(doc, url), ansi, "Windows 1252")
    }

    // MARK: - One character

    /// Typing one character adds exactly its bytes at that place; undoing
    /// it gives the original file back.
    func testTypingACharacterAddsOnlyItsBytes() throws {
        // `@` marks where the character goes; it is not in the file.
        let marked = "Gru\u{308}ße\r\nb\rc\n\u{FEFF}d\0@ e\u{2028}👍🏽 é e\u{301}"
        let parts = marked.components(separatedBy: "@")
        let location = (parts[0] as NSString).length
        for layout in Layout.allCases {
            let original = layout.mark + layout.bytes(parts[0]) + layout.bytes(parts[1])
            let edited = layout.mark + layout.bytes(parts[0]) + layout.bytes("x") + layout.bytes(parts[1])
            try assertTyping("x", at: location, turns: original, into: edited, "\(layout)")
        }
    }

    func testTypingInAWindows1252FileAddsOnlyItsByte() throws {
        let head: [UInt8] = Array("Gr".utf8) + [0xFC, 0xDF] + Array("e".utf8)
        let tail: [UInt8] = [0x0D, 0x0A, 0x93, 0x71, 0x94, 0x0D, 0x80]
        try assertTyping("ä", at: 5, turns: head + tail, into: head + [0xE4] + tail, "Windows 1252")
    }

    private func assertTyping(_ character: String, at location: Int, turns original: [UInt8],
                              into edited: [UInt8], _ name: String,
                              file: StaticString = #filePath, line: UInt = #line) throws {
        let (doc, url) = try open(original)
        doc.textView.setSelectedRange(NSRange(location: location, length: 0))
        edit(doc) {
            doc.textView.insertText(character, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        assertBytes(try savedBytes(doc, url), edited, "\(name), typed", file: file, line: line)
        undo(doc)
        assertBytes(try savedBytes(doc, url), original, "\(name), undone", file: file, line: line)
    }

    // MARK: - Checkbox and table cell

    /// Surroundings that a rewrite of more than the edited span would
    /// normalise: decomposed umlauts, mixed line breaks, U+2028, odd
    /// spacing in the table, no final line break.
    private let before = "Gru\u{308}ße\r\n\r\n"
    private let after = "\r\n\r\nrest\u{2028}  \nEnde e\u{301}"

    func testTogglingACheckboxChangesOnlyItsCharacter() throws {
        for layout in [Layout.utf8, .utf16LE] {
            func file(_ box: String) -> [UInt8] {
                layout.mark + layout.bytes(before + "* [" + box + "]  A\u{308}pfel" + after)
            }
            let (doc, url) = try open(file(" "))
            let tv = doc.textView
            tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
            XCTAssertTrue(HostedDocument.spin(until: { firstSubview(CheckboxView.self, in: tv) != nil }))
            let box = try XCTUnwrap(firstSubview(CheckboxView.self, in: tv))
            edit(doc) { _ = box.accessibilityPerformPress() }
            assertBytes(try savedBytes(doc, url), file("x"), "\(layout), checked")
            undo(doc)
            assertBytes(try savedBytes(doc, url), file(" "), "\(layout), undone")
        }
    }

    func testEditingATableCellChangesOnlyThatCell() throws {
        for layout in [Layout.utf8, .utf16BE] {
            func file(_ cell: String) -> [UInt8] {
                layout.mark + layout.bytes(before + "|A |  B|\r\n|:--|--:|\r\n|o\u{308}|" + cell + " \t|" + after)
            }
            let (doc, url) = try open(file("alt"))
            let tv = doc.textView
            tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
            XCTAssertTrue(HostedDocument.spin(until: { firstSubview(TableBlockView.self, in: tv) != nil }))
            let table = try XCTUnwrap(firstSubview(TableBlockView.self, in: tv))
            table.onEditCell?(0, 1, try XCTUnwrap(table.cellRect(row: 0, col: 1)))
            let field = try XCTUnwrap(firstSubview(NSTextField.self, in: table), "the cell editor must open")
            edit(doc) {
                field.stringValue = "neu 😀"
                _ = field.delegate?.control?(field, textView: NSTextView(),
                                             doCommandBy: #selector(NSResponder.insertNewline(_:)))
            }
            assertBytes(try savedBytes(doc, url), file("neu 😀"), "\(layout), edited")
            undo(doc)
            assertBytes(try savedBytes(doc, url), file("alt"), "\(layout), undone")
        }
    }
}
