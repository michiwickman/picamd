import XCTest
import AppKit
@testable import PicaMD

/// A long document in a real window. Text far from the visible part is
/// laid out in the background; the reader must not notice.
@MainActor
final class LongDocumentTests: XCTestCase {

    private var hosted: HostedDocument?

    override func tearDown() async throws {
        hosted?.close()
        hosted = nil
        try await super.tearDown()
    }

    private func openLongDocument() throws -> PicaMDTextView {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("long-\(UUID().uuidString).md")
        try EditorBenchmarks.sample(bytes: 200_000).write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let doc = try HostedDocument.open(url, in: self)
        hosted = doc
        // Until the background layout has reached the end.
        var height: CGFloat = 0
        HostedDocument.spin(until: {
            defer { height = doc.textView.frame.height }
            HostedDocument.spin(0.4)
            return doc.textView.frame.height == height
        }, timeout: 10)
        return doc.textView
    }

    /// The scroller's size and place come from the text view's height.
    func testTypingKeepsHeightAndScrollPosition() throws {
        let tv = try openLongDocument()
        let clip = try XCTUnwrap(tv.enclosingScrollView?.contentView)
        let text = tv.string as NSString
        let middle = text.range(of: "Der zweite Satz", options: [],
                                range: NSRange(location: text.length / 2, length: text.length / 2))
        tv.setSelectedRange(NSRange(location: middle.location, length: 0))
        tv.scrollRangeToVisible(middle)
        HostedDocument.spin(0.8)
        let height = tv.frame.height, origin = clip.bounds.origin.y
        XCTAssertGreaterThan(height, 20 * clip.bounds.height, "precondition: a long document")

        for _ in 0..<5 {
            tv.insertText("ä", replacementRange: NSRange(location: NSNotFound, length: 0))
            for _ in 0..<8 {
                XCTAssertEqual(tv.frame.height, height, accuracy: 40)
                XCTAssertEqual(clip.bounds.origin.y, origin, accuracy: 40)
                HostedDocument.spin(0.02)
            }
        }
    }

    /// Scrolled to at once, a far table is in place with the band the
    /// text reserves for it.
    func testAFarTableIsInPlaceRightAfterAJump() throws {
        let tv = try openLongDocument()
        let table = try XCTUnwrap(BlockExtractor.extract(from: tv.string).last { $0.kind == .table })
        XCTAssertFalse(tv.subviews.contains { ($0 as? TableBlockView)?.block.range == table.range })
        tv.scrollRangeToVisible(table.range)
        let view = try XCTUnwrap(tv.subviews.compactMap { $0 as? TableBlockView }
            .first { $0.block.range == table.range }, "no view for the table at \(table.range)")
        let layout = try XCTUnwrap(tv.layoutManager), container = try XCTUnwrap(tv.textContainer)
        let band = layout.boundingRect(forGlyphRange: layout.glyphRange(
            forCharacterRange: table.range, actualCharacterRange: nil), in: container)
        XCTAssertEqual(view.frame.midY, band.midY + tv.textContainerInset.height, accuracy: 6)
        XCTAssertTrue(view.frame.intersects(tv.visibleRect))
    }
}
