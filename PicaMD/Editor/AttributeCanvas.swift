import AppKit

/// What a highlight pass needs to colour text.
@MainActor
protocol AttributeWriter {
    func addAttribute(_ name: NSAttributedString.Key, value: Any, range: NSRange)
}

extension NSTextStorage: AttributeWriter {}

/// The slice of the text storage a highlight pass repaints, as a copy.
///
/// A pass starts from bare text and lays its attributes over it layer by
/// layer. Done on the storage itself, each caret move threw away the
/// layout of the whole slice, and of everything between the slice and the
/// front matter or the farthest task box, because the storage reports one
/// edited range for all its changes. The canvas takes the layers instead,
/// and `commit()` writes only the runs that came out different, which for
/// a caret move is usually the markup the caret left and entered.
@MainActor
final class AttributeCanvas: AttributeWriter {
    private struct Segment {
        let range: NSRange
        let text: NSMutableAttributedString

        /// The part of `range` (document offsets) in this segment, in its own.
        func local(_ range: NSRange) -> NSRange? {
            let part = NSIntersectionRange(range, self.range)
            return part.length > 0 ? NSRange(location: part.location - self.range.location, length: part.length) : nil
        }
    }

    private let storage: NSTextStorage
    /// Ascending, without overlap.
    private let segments: [Segment]
    /// Single attributes for text outside the segments (the box of a task
    /// far away, the reserved band of a block that starts above the slice).
    private var outside: [(name: NSAttributedString.Key, value: Any, range: NSRange)] = []

    var length: Int { storage.length }

    /// Changes this far apart are committed as edits of their own, so the
    /// layout between them stays.
    private static let maximumGap = 500

    /// An attributed string moves all the runs behind the one it inserts,
    /// so painting a whole document into one costs its length squared.
    private static let segmentLength = 8000

    /// `ranges` are widened to whole paragraphs: paragraph styles apply to
    /// all of a paragraph or none.
    init(_ storage: NSTextStorage, ranges: [NSRange]) {
        self.storage = storage
        let text = storage.mutableString
        var segments: [Segment] = []
        for range in NSRange.union(ranges.map(text.paragraphRange)) {
            var start = range.location
            while start < NSMaxRange(range) {
                let last = min(start + Self.segmentLength, NSMaxRange(range)) - 1
                let end = NSMaxRange(text.paragraphRange(for: NSRange(location: last, length: 0)))
                let part = NSRange(location: start, length: end - start)
                segments.append(Segment(range: part, text: NSMutableAttributedString(
                    attributedString: storage.attributedSubstring(from: part))))
                start = end
            }
        }
        self.segments = segments
    }

    /// The segments that `range` touches.
    private func segments(in range: NSRange) -> ArraySlice<Segment> {
        var low = 0, high = segments.count
        while low < high {
            let middle = (low + high) / 2
            if NSMaxRange(segments[middle].range) <= range.location { low = middle + 1 } else { high = middle }
        }
        return segments[low...].prefix { $0.range.location < NSMaxRange(range) }
    }

    // MARK: - Painting, in document offsets

    func setAttributes(_ attributes: [NSAttributedString.Key: Any], range: NSRange) {
        for segment in segments(in: range) {
            if let local = segment.local(range) { segment.text.setAttributes(attributes, range: local) }
        }
    }

    func addAttribute(_ name: NSAttributedString.Key, value: Any, range: NSRange) {
        var rest = range
        for segment in segments(in: range) {
            guard let local = segment.local(rest) else { continue }
            segment.text.addAttribute(name, value: value, range: local)
            if rest.location < segment.range.location {
                outside.append((name, value, NSRange(location: rest.location,
                                                     length: segment.range.location - rest.location)))
            }
            let end = NSMaxRange(rest)
            let next = min(end, NSMaxRange(segment.range))
            rest = NSRange(location: next, length: end - next)
        }
        if rest.length > 0 { outside.append((name, value, rest)) }
    }

    func addAttributes(_ attributes: [NSAttributedString.Key: Any], range: NSRange) {
        for (name, value) in attributes { addAttribute(name, value: value, range: range) }
    }

    func removeAttribute(_ name: NSAttributedString.Key, range: NSRange) {
        for segment in segments(in: range) {
            if let local = segment.local(range) { segment.text.removeAttribute(name, range: local) }
        }
    }

    func attribute(_ name: NSAttributedString.Key, at location: Int) -> Any? {
        if let segment = segments(in: NSRange(location: location, length: 1)).first {
            return segment.text.attribute(name, at: location - segment.range.location, effectiveRange: nil)
        }
        return storage.attribute(name, at: location, effectiveRange: nil)
    }

    /// The runs of `name` in the painted part of `range`. A snapshot, so
    /// the caller may repaint while it walks them.
    func runs(of name: NSAttributedString.Key, in range: NSRange) -> [(value: Any?, range: NSRange)] {
        var runs: [(value: Any?, range: NSRange)] = []
        for segment in segments(in: range) {
            guard let local = segment.local(range) else { continue }
            segment.text.enumerateAttribute(name, in: local) { value, run, _ in
                runs.append((value, NSRange(location: run.location + segment.range.location, length: run.length)))
            }
        }
        return runs
    }

    // MARK: - Writing back

    /// Write every run that differs from the storage.
    /// - Returns: whether there was one.
    func commit() -> Bool {
        var changes: [(range: NSRange, attributes: [NSAttributedString.Key: Any])] = []
        for segment in segments {
            // The storage substitutes fonts for characters the font lacks
            // and evens out paragraph styles; compare like with like.
            let full = NSRange(location: 0, length: segment.text.length)
            let fixed = NSMutableAttributedString(attributedString: segment.text)
            fixed.fixAttributes(in: full)
            var location = 0
            while location < full.length {
                var wantedRun = NSRange(), currentRun = NSRange()
                let wanted = fixed.attributes(at: location, effectiveRange: &wantedRun)
                let current = storage.attributes(at: segment.range.location + location, effectiveRange: &currentRun)
                let end = min(NSMaxRange(wantedRun), NSMaxRange(currentRun) - segment.range.location, full.length)
                if !(wanted as NSDictionary).isEqual(to: current) {
                    segment.text.enumerateAttributes(in: NSRange(location: location, length: end - location)) { attributes, run, _ in
                        changes.append((NSRange(location: run.location + segment.range.location, length: run.length),
                                        attributes))
                    }
                }
                location = end
            }
        }
        changes.sort { $0.range.location < $1.range.location }
        var end: Int?
        for change in changes {
            if let last = end, change.range.location - last > Self.maximumGap {
                storage.endEditing()
                end = nil
            }
            if end == nil { storage.beginEditing() }
            storage.setAttributes(change.attributes, range: change.range)
            end = NSMaxRange(change.range)
        }
        if end != nil { storage.endEditing() }

        var wrote = !changes.isEmpty
        for (name, value, range) in outside {
            var stale: [NSRange] = []
            storage.enumerateAttribute(name, in: range) { current, run, _ in
                if !((current as AnyObject?)?.isEqual(value) ?? false) { stale.append(run) }
            }
            for run in stale { storage.addAttribute(name, value: value, range: run) }
            if !stale.isEmpty { wrote = true }
        }
        outside = []
        return wrote
    }
}
