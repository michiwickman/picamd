import XCTest
import AppKit
@testable import PicaMD

/// Cost of opening, typing, moving the caret, scrolling and closing, in a
/// real document window. Not a pass/fail test: skipped unless
/// `PICAMD_BENCH` names the file the results are appended to (one JSON
/// object per line). Run it from a Release build:
///
///     TEST_RUNNER_PICAMD_BENCH=/tmp/bench.jsonl xcodebuild … \
///       -configuration Release ENABLE_TESTABILITY=YES DEPLOYMENT_POSTPROCESSING=NO \
///       -only-testing:PicaMDTests/EditorBenchmarks test
///
/// Instructions are the number to compare: they hardly depend on what
/// else the Mac is doing, unlike wall-clock time.
@MainActor
final class EditorBenchmarks: XCTestCase {

    private struct Usage {
        var instructions: UInt64
        var cycles: UInt64
        var footprint: UInt64
        var peak: UInt64
        var time: UInt64

        static func now() -> Usage {
            var info = rusage_info_v6()
            withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    _ = proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
                }
            }
            return Usage(instructions: info.ri_instructions, cycles: info.ri_cycles,
                         footprint: info.ri_phys_footprint,
                         peak: info.ri_lifetime_max_phys_footprint,
                         time: DispatchTime.now().uptimeNanoseconds)
        }
    }

    private var output: URL!

    override func setUpWithError() throws {
        guard let path = ProcessInfo.processInfo.environment["PICAMD_BENCH"] else {
            throw XCTSkip("set PICAMD_BENCH to run")
        }
        output = URL(fileURLWithPath: path)
    }

    func testSmallDocument() throws { try run("4kB", bytes: 4_000) }
    func testMediumDocument() throws { try run("100kB", bytes: 100_000) }
    func testLargeDocument() throws { try run("1MB", bytes: 1_000_000) }

    /// Mixed prose, lists, tasks, tables and code, with umlauts, so no
    /// string stays ASCII.
    static func sample(bytes: Int) -> String {
        var text = "---\ntitle: Messung\ntags: [a, b]\n---\n\n# Übersicht\n\n"
        var n = 0
        while text.utf8.count < bytes {
            n += 1
            text += """
            ## Abschnitt \(n) mit **fett** und `code`

            Ein längerer Absatz über Grüße, *kursive* Wörter, ~~gestrichene~~ und ==markierte== \
            Stellen, dazu ein [Verweis](https://example.com/\(n)) und eine Formel $a_\(n) + b$. \
            Der zweite Satz enthält __noch mehr__ Text, damit Zeilen umbrechen.

            - Punkt eins
            - [ ] Offene Aufgabe \(n)
            - [x] Erledigte Aufgabe mit **Betonung**

            > Ein Zitat mit <kbd>⌘F</kbd> darin.

            """
            if n % 5 == 0 {
                text += "| Größe | Wert |\n|---|---:|\n| Länge \(n) | 12 |\n| Höhe | 7 |\n\n"
            }
            if n % 7 == 0 {
                text += "```swift\nfunc f\(n)(_ x: Int) -> Int {\n    return x + \(n) // plus\n}\n```\n\n"
            }
        }
        return text
    }

    private func run(_ name: String, bytes: Int) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bench-\(UUID().uuidString).md")
        try Self.sample(bytes: bytes).write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        // Warm the app (first window, fonts, regexes) outside the numbers.
        try HostedDocument.untitled().close()
        HostedDocument.spin(0.5)

        var result: [String: Any] = ["doc": name]
        /// Per-repeat cost of `body`, including the debounced passes it
        /// sets off; `sync` is what `body` itself costs while it holds the
        /// main thread. Its time depends on the clock the CPU happens to run
        /// at after the pause, hence instructions and GHz next to it.
        func measure(_ key: String, _ repeats: Int, _ settle: TimeInterval, _ body: (Int) -> Void) {
            var sync: [Double] = [], work: [Double] = [], clock: [Double] = []
            let start = Usage.now()
            for i in 0..<repeats {
                let from = Usage.now()
                body(i)
                let to = Usage.now()
                sync.append(Double(to.time - from.time) / 1e6)
                work.append(Double(to.instructions - from.instructions) / 1e6)
                clock.append(Double(to.cycles - from.cycles) / Double(max(1, to.time - from.time)))
                HostedDocument.spin(settle)
            }
            let end = Usage.now()
            result["\(key)_Minstr"] = Double(end.instructions - start.instructions) / 1e6 / Double(repeats)
            result["\(key)_sync_ms"] = sync.sorted()[repeats / 2]
            result["\(key)_sync_Minstr"] = work.sorted()[repeats / 2]
            result["\(key)_sync_GHz"] = clock.sorted()[repeats / 2]
        }

        let before = Usage.now()
        var hosted: HostedDocument!
        try autoreleasepool { hosted = try HostedDocument.open(url, in: self) }
        HostedDocument.spin(1.0)
        let opened = Usage.now()
        result["open_Minstr"] = Double(opened.instructions - before.instructions) / 1e6
        result["open_MB"] = (Double(opened.footprint) - Double(before.footprint)) / 1_048_576

        // The locals must not keep the closed window's views alive.
        try autoreleasepool { try edit(hosted.textView, measure: measure) }
        let edited = Usage.now()
        result["edited_MB"] = (Double(edited.footprint) - Double(before.footprint)) / 1_048_576
        weak var textView: PicaMDTextView?
        textView = hosted.textView
        autoreleasepool { hosted.close() }
        hosted = nil
        HostedDocument.spin(2.0)
        result["released"] = textView == nil ? 1 : 0
        let closed = Usage.now()
        result["closed_MB"] = (Double(closed.footprint) - Double(before.footprint)) / 1_048_576
        result["peak_MB"] = Double(closed.peak) / 1_048_576

        try append(result)
    }

    private func edit(_ tv: PicaMDTextView,
                      measure: (String, Int, TimeInterval, (Int) -> Void) -> Void) throws {
        let clip = try XCTUnwrap(tv.enclosingScrollView?.contentView)
        let middle = (tv.string as NSString).range(of: "Der zweite Satz",
            options: [], range: NSRange(location: tv.textStorage!.length / 2, length: tv.textStorage!.length / 2))
        tv.setSelectedRange(NSRange(location: middle.location == NSNotFound ? 0 : middle.location, length: 0))
        tv.scrollRangeToVisible(tv.selectedRange())
        HostedDocument.spin(1.0)

        measure("idle", 5, 0.1) { _ in }
        measure("type", 20, 0.1) { i in
            tv.insertText(i % 6 == 5 ? " " : "ä", replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        HostedDocument.spin(0.5)
        measure("burst", 60, 0.004) { _ in
            tv.insertText("e", replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        HostedDocument.spin(0.5)
        measure("caret", 20, 0.05) { _ in tv.moveRight(nil) }
        HostedDocument.spin(0.3)
        measure("scroll", 60, 0.008) { _ in
            clip.scroll(to: NSPoint(x: 0, y: clip.bounds.origin.y + 60))
            tv.enclosingScrollView?.reflectScrolledClipView(clip)
        }
        HostedDocument.spin(0.5)
    }

    private func append(_ result: [String: Any]) throws {
        var line = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        line.append(0x0A)
        if let handle = try? FileHandle(forWritingTo: output) {
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
            try handle.close()
        } else {
            try line.write(to: output)
        }
    }
}
