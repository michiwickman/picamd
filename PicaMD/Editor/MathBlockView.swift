import Foundation
import WebKit

/// `$$...$$` math block rendered via KaTeX in a WKWebView.
///
/// KaTeX is bundled with the app (`Resources/katex/`), staged into a
/// writeable cache directory at first use, and loaded via `loadFileURL`
/// so the editor renders math offline — no CDN dependency.
final class MathBlockView: WebViewBlockView {
    override func page(isDark: Bool) -> (html: String, folder: URL) {
        MathRenderingBundle.ensureInstalled()

        // Strip `$$` fences from the source. Order matters here: the
        // mathBlock regex ends with `\s*$` which can include the trailing
        // newline in the captured payload, so we trim *first* and only
        // then check the fences — otherwise `hasSuffix("$$")` is false
        // and the closing fence sticks, KaTeX trips on it and falls back.
        var content = block.payload.trimmingCharacters(in: .whitespacesAndNewlines)
        if content.hasPrefix("$$") { content = String(content.dropFirst(2)) }
        if content.hasSuffix("$$") { content = String(content.dropLast(2)) }
        content = content.trimmingCharacters(in: .whitespacesAndNewlines)

        setAccessibilitySource(content)
        let escaped = Self.templateLiteral(content)
        let (bg, fg) = Self.pageColors(isDark: isDark)

        let html = """
        <!DOCTYPE html>
        <html><head>
        <meta charset="utf-8">
        <link rel="stylesheet" href="katex.min.css">
        <style>
          html, body { margin:0; padding:0; background:\(bg); color:\(fg);
                       font-family: -apple-system, system-ui, sans-serif;
                       overflow:hidden; }
          body { padding:6px 8px; }
          #math { font-size:18px; text-align:center; padding:4px 0; }
          .qmd-fallback { background:transparent; color:inherit; text-align:left;
                          font-family: ui-monospace, 'SF Mono', monospace;
                          font-size:13px; }
        </style>
        </head><body>
        <div id="math"></div>
        <script src="katex.min.js"
                onerror="renderFallback('katex.min.js failed to load')"></script>
        <script>
        function renderFallback(reason) {
          document.getElementById('math').innerHTML =
            '<pre class="qmd-fallback">' +
              `\(escaped)`.replace(/&/g,'&amp;').replace(/</g,'&lt;') +
            '</pre>';
          if (window.webkit) window.webkit.messageHandlers.height.postMessage(document.body.scrollHeight);
        }
        function tryRender() {
          if (window.katex) {
            try {
              katex.render(`\(escaped)`, document.getElementById('math'),
                            { displayMode: true, throwOnError: false });
            } catch (e) { renderFallback('katex.render: ' + e.message); }
            if (window.webkit) window.webkit.messageHandlers.height.postMessage(document.body.scrollHeight);
          } else {
            setTimeout(tryRender, 50);
          }
        }
        tryRender();
        </script>
        </body></html>
        """

        return (html, MathRenderingBundle.cacheDir)
    }
}
