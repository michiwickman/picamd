import AppKit
import WebKit

/// Base class for block overlays that render via a small WKWebView
/// (KaTeX math, Mermaid diagrams). Subclasses provide the page; this
/// class handles loading, dynamic height reporting back to the host, and
/// dark-mode reload.
///
/// The page is written next to the scripts it uses and opened with
/// `loadFileURL`, because WKWebView doesn't let a page loaded from a
/// string reach local files.
class WebViewBlockView: BlockAttachmentView {
    private let webView: WKWebView
    private var lastHeight: CGFloat = 80
    var onHeightChange: ((CGFloat) -> Void)?

    /// The page written for this view; deleted with it, so the cache
    /// doesn't grow.
    private var stagedFileURL: URL?

    /// Unique per view. Staged HTML files used to be named after the
    /// block's character offset, so two windows with a math block at the
    /// same offset overwrote (and deleted) each other's file.
    private let stagingID = UUID().uuidString

    /// Palette darkness the current HTML was rendered for. Reloading is
    /// only needed when that flips — not for every theme tweak (font
    /// size slider, status-bar toggle…), which reloaded every KaTeX and
    /// Mermaid view in every window.
    private var renderedDark: Bool?

    override init(block: ExtractedBlock, documentURL: URL?) {
        let cfg = WKWebViewConfiguration()
        let prefs = WKWebpagePreferences()
        prefs.allowsContentJavaScript = true
        cfg.defaultWebpagePreferences = prefs
        self.webView = WKWebView(frame: .zero, configuration: cfg)
        super.init(block: block, documentURL: documentURL)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        // NOTE: a `@MainActor` class's `deinit` is *nonisolated* under
        // Swift 6, so it may NOT touch the main-actor-isolated WKWebView
        // here (Xcode 16 rejects it). The WebView teardown lives in the
        // main-actor `tearDownWebView()` below, which the owning
        // BlockOverlayManager calls before it drops the view. ARC also
        // tears the WKWebView down when this view deallocates.
        //
        // Deleting the staged HTML file IS nonisolated-safe (FileManager
        // is thread-safe and `stagedFileURL` is a plain stored property).
        if let url = stagedFileURL {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Stop any in-flight load and detach handlers so the WebContent
    /// process isn't kept alive past eviction. Must be called on the
    /// main actor (the owning manager is `@MainActor`) BEFORE the view is
    /// removed/released — `deinit` can't do this under Swift 6.
    func tearDownWebView() {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeAllScriptMessageHandlers()
    }

    override func setupContent() {
        layer?.cornerRadius = 6
        layer?.backgroundColor = NSColor(white: 0.5, alpha: 0.04).cgColor

        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.setValue(false, forKey: "drawsBackground")
        webView.navigationDelegate = nil
        addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            webView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            webView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            webView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])
        loadHTML()
    }

    /// Subclasses return the page for `block`, and the prepared folder that
    /// holds the scripts it loads. The page posts its height to the
    /// `height` message handler.
    func page(isDark: Bool) -> (html: String, folder: URL) {
        fatalError("subclasses provide the page")
    }

    private func loadHTML() {
        renderedDark = isDark
        let userContent = webView.configuration.userContentController
        userContent.removeAllScriptMessageHandlers()
        userContent.add(WebViewHeightHandler { [weak self] h in
            guard let self = self else { return }
            if abs(h - self.lastHeight) > 1 {
                self.lastHeight = h
                self.onHeightChange?(h + 16)
            }
        }, name: "height")

        let (html, folder) = page(isDark: isDark)
        let url = folder.appendingPathComponent("\(block.kind == .mermaid ? "mermaid" : "math")-\(stagingID).html")
        do {
            try html.write(to: url, atomically: true, encoding: .utf8)
            stagedFileURL = url
            webView.loadFileURL(url, allowingReadAccessTo: folder)
        } catch {
            NSLog("PicaMD: failed to stage block HTML: \(error)")
            webView.loadHTMLString(html, baseURL: nil)
        }
    }

    /// VoiceOver reads the block's source.
    func setAccessibilitySource(_ source: String) {
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityValue(source)
    }

    /// `source` for a JS template literal inside a <script> element.
    /// `<\/` is a no-op escape in JS (yields `</`), but the HTML parser no
    /// longer sees the end tag: a document containing `</script>` would
    /// otherwise close the element early and run whatever HTML follows.
    static func templateLiteral(_ source: String) -> String {
        source
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "`", with: "\\`")
            .replacingOccurrences(of: "$", with: "\\$")
            .replacingOccurrences(of: "</", with: "<\\/")
    }

    static func pageColors(isDark: Bool) -> (background: String, text: String) {
        isDark ? ("#1d1d1f", "#e0e0e0") : ("#fafafa", "#1a1a1a")
    }

    override func desiredHeight(for width: CGFloat) -> CGFloat {
        max(60, lastHeight + 12)
    }

    override func appearanceChanged() {
        guard renderedDark != isDark else { return }
        loadHTML()
    }
}

/// JS↔Swift bridge for dynamic height reporting from KaTeX/Mermaid render.
private final class WebViewHeightHandler: NSObject, WKScriptMessageHandler {
    let cb: (CGFloat) -> Void
    init(_ cb: @escaping (CGFloat) -> Void) { self.cb = cb }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if let n = message.body as? CGFloat {
            cb(n)
        } else if let d = message.body as? Double {
            cb(CGFloat(d))
        } else if let i = message.body as? Int {
            cb(CGFloat(i))
        }
    }
}
