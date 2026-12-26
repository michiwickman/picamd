import XCTest

/// The extension's principal class is a `QLPreviewProvider`. macOS only
/// treats it as one with `QLIsDataBasedPreview`; without the key the
/// extension aborted and Finder showed no preview.
final class QuickLookInfoTests: XCTestCase {

    func testExtensionDeclaresADataBasedPreview() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("PicaMDQuickLook/Info.plist")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        let info = try XCTUnwrap(plist as? [String: Any])
        let attributes = (info["NSExtension"] as? [String: Any])?["NSExtensionAttributes"] as? [String: Any]
        XCTAssertEqual(attributes?["QLIsDataBasedPreview"] as? Bool, true)
    }
}
