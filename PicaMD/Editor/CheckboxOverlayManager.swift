import AppKit

/// One inline task-list item discovered in the markdown source. The
/// fields cover everything the highlighter and overlay manager need
/// without making either re-parse the line.
struct TaskListMatch: Hashable, Sendable {
    /// Range of the entire line — used with `cursor.touchesBlock(...)` by
    /// both the highlighter and the overlay manager, so the overlay hides
    /// while the caret is on the line and the user edits the raw `[ ]`.
    let lineRange: NSRange
    /// Range of the literal `[ ]` or `[x]` (always 3 characters).
    let boxRange: NSRange
    /// Range from after the checkbox+space to end-of-line. Used for
    /// strike-through + dimmed colour when the item is checked.
    let textRange: NSRange
    /// Current state derived from the source: `[x]` (any case) → true.
    let checked: Bool
}

/// Manages a pool of `CheckboxView` instances overlayed on the
/// `NSTextView`'s glyph rects. Mirrors the architecture of
/// `BlockOverlayManager` but for inline single-glyph attachments
/// instead of full-paragraph blocks.
///
/// The textview's text storage retains the original `[ ]`/`[x]`
/// markdown chars; the highlighter conceals them with `.clear`
/// foreground colour while the cursor is off the line, and the views
/// in this manager paint a real checkbox at the corresponding glyph
/// rect. When the cursor enters the line, the highlighter restores
/// the accent foreground and this manager hides its overlay so the
/// user edits raw markup just like every other syntax token in PicaMD.
@MainActor
final class CheckboxOverlayManager {
    weak var textView: NSTextView?
    var theme: EditorTheme = .default

    /// Closure called when a checkbox is toggled. Receives the box-range
    /// in the *current* source coordinate system and the new desired
    /// state. Wired by the coordinator to a `NSTextStorage.replaceCharacters`
    /// edit so the change goes through the standard undo path.
    var onToggle: ((NSRange, Bool) -> Void)?

    /// Index-stable pool of reusable `CheckboxView` instances, one per
    /// entry of `bound`: an edit above the first checkbox shifts every
    /// range, and must rebind the views, not rebuild them.
    private var pool: [CheckboxView] = []

    /// What the pool shows, for the early return when nothing changed.
    private struct Item: Equatable {
        let match: TaskListMatch
        /// The item text names each checkbox for VoiceOver. Compared too:
        /// retyping a task without changing its length keeps every range.
        let text: String
        /// Hidden while the caret is on the line, so the user edits the raw
        /// markup. The same predicate as the highlighter's reveal.
        let isActive: Bool
    }
    private var bound: [Item] = []
    private var lastAccent: NSColor?
    private var lastBackground: NSColor?

    /// All tasks outside code and math, and the caret, of the last pass.
    private var tasks: [TaskListMatch] = []
    private var cursorRanges: [NSRange] = []
    /// The characters whose tasks have a view; nil for the whole document.
    private var coverage: NSRange?

    /// Up to this many tasks each get a view. Beyond it only those within
    /// a few screens of the visible text do: thousands of views made
    /// every edit of a long list slow, and cost memory for boxes nobody
    /// sees.
    static let maximumUnboundedTasks = 200

    /// Cached size of one checkbox in points. Tuned so the box visually
    /// matches the cap-height of the editor's body font at the default
    /// size. If a user picks a much larger base size the box will look
    /// proportionally small but remain functional.
    private let boxSize: CGFloat = 14

    // MARK: - Public API

    /// Sync overlay views with the current set of matches. Adds/removes
    /// views as needed and repositions all visible ones.
    ///
    /// `protectedRanges` are code-fence / math-block / frontmatter spans:
    /// a `- [ ]` line inside ``` … ``` is NOT a real task item, so we must
    /// not paint a clickable checkbox over it (a click would rewrite the
    /// user's documented code). The highlighter skips these same ranges,
    /// so the two stay in lock-step.
    func update(matches: [TaskListMatch],
                cursorActiveRanges: [NSRange],
                protectedRanges: [NSRange] = []) {
        tasks = matches.filter { !$0.lineRange.startsInside(ascending: protectedRanges) }
        cursorRanges = cursorActiveRanges
        bind()
    }

    /// Give the tasks near the visible text their views.
    private func bind() {
        guard let textView, let storage = textView.textStorage else { return }
        // Before the first layout nothing is visible, and nothing covered.
        coverage = tasks.count > Self.maximumUnboundedTasks
            ? textView.characterRange(screensAround: 3) ?? NSRange(location: 0, length: 0) : nil
        let source = storage.mutableString
        let items = tasks.compactMap { match -> Item? in
            guard NSMaxRange(match.lineRange) <= source.length,
                  coverage.map({ NSLocationInRange(match.boxRange.location, $0) }) ?? true else { return nil }
            return Item(match: match, text: source.substring(with: match.textRange),
                        isActive: cursorRanges.contains { $0.touchesBlock(match.lineRange) })
        }
        let accent = theme.effectiveAccent
        let background = theme.palette.bg
        if items != bound || accent != lastAccent || background != lastBackground {
            while pool.count < items.count {
                let view = CheckboxView(frame: .zero)
                textView.addSubview(view)
                pool.append(view)
            }
            while pool.count > items.count { pool.removeLast().removeFromSuperview() }
            for (item, view) in zip(items, pool) {
                view.onToggle = { [weak self] in
                    self?.onToggle?(item.match.boxRange, !item.match.checked)
                }
                view.isChecked = item.match.checked
                view.taskText = item.text
                if view.accentColor != accent { view.accentColor = accent }
                if view.backgroundFillColor != background { view.backgroundFillColor = background }
                view.isHidden = item.isActive
            }
            bound = items
            lastAccent = accent
            lastBackground = background
        }
        // Also with the same checkboxes: the text around them may have
        // reflowed (resize, outline toggle, a math block reporting its
        // height).
        reposition()
    }

    /// The text was scrolled: tasks that came near it need their views.
    func visibleTextChanged() {
        guard let coverage, let visible = textView?.characterRange(screensAround: 0),
              NSIntersectionRange(visible, coverage).length < visible.length else { return }
        bind()
    }

    /// Put the views on their glyphs.
    func reposition() {
        for (item, view) in zip(bound, pool) where !view.isHidden {
            guard let frame = computeFrame(for: item.match.boxRange), frame != view.frame else { continue }
            view.frame = frame
        }
    }

    // MARK: - Source extraction

    /// Every `- [ ]` / `- [x]` item. Used by both `SyntaxHighlighter` (for
    /// concealment + strike-through) and `update(...)` (for view
    /// placement), through `MarkdownStructure`.
    nonisolated private static let taskListRegex = try! NSRegularExpression(
        pattern: #"^([ \t]*[-*+][ \t]+)(\[[ xX]\])([ \t]+)(.*)$"#,
        options: [.anchorsMatchLines]
    )

    /// Code fences and math blocks: a `- [ ]` line in there is neither
    /// concealed nor given a checkbox.
    nonisolated static func protectedRanges(in source: String) -> [NSRange] {
        MarkdownStructure(source).codeAndMath
    }

    nonisolated static func extractMatches(from source: String) -> [TaskListMatch] {
        taskMatches(in: MarkdownScan(source))
    }

    nonisolated static func taskMatches(in scan: MarkdownScan) -> [TaskListMatch] {
        let ns = scan.source as NSString
        return scan.matches(taskListRegex, at: scan.bullets).map { match in
            // Group 0: full line. Group 2: `[ ]` or `[x]`. Group 4: rest.
            let box = match.range(at: 2)
            return TaskListMatch(lineRange: match.range, boxRange: box, textRange: match.range(at: 4),
                                 checked: ns.character(at: box.location + 1) != 0x20)
        }
    }

    // MARK: - Private

    private func computeFrame(for range: NSRange) -> NSRect? {
        guard let textView = textView,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer else { return nil }
        let storageLength = textView.textStorage?.length ?? 0
        guard range.location + range.length <= storageLength else { return nil }
        let glyphRange = layoutManager.glyphRange(forCharacterRange: range,
                                                    actualCharacterRange: nil)
        guard glyphRange.length > 0 else { return nil }
        let bounding = layoutManager.boundingRect(forGlyphRange: glyphRange,
                                                    in: textContainer)
        let inset = textView.textContainerInset
        return NSRect(
            x: bounding.minX + inset.width,
            y: bounding.minY + inset.height + max(0, (bounding.height - boxSize) / 2),
            width: boxSize,
            height: boxSize
        )
    }
}

extension NSTextView {
    /// The characters in the visible part of the text, extended by
    /// `screens` times its height above and below; nil before layout.
    func characterRange(screensAround screens: CGFloat) -> NSRange? {
        guard let layoutManager, let textContainer, visibleRect.height > 0 else { return nil }
        let rect = visibleRect.insetBy(dx: 0, dy: -visibleRect.height * screens)
        let glyphs = layoutManager.glyphRange(forBoundingRect: rect, in: textContainer)
        return layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
    }
}
