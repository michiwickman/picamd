import Foundation
import WebKit

/// ` ```mermaid ... ``` ` block rendered via mermaid.js in a WKWebView.
///
/// Mermaid is downloaded on first use into the cache dir (it's too
/// large to bundle). If the user is offline at first-render the block
/// falls back to source-as-code; once the download lands, future
/// renders pick up the cached copy.
final class MermaidBlockView: WebViewBlockView {
    override func page(isDark: Bool) -> (html: String, folder: URL) {
        let cacheDir = MermaidRenderingBundle.cacheDir
        try? FileManager.default.createDirectory(at: cacheDir,
                                                  withIntermediateDirectories: true)

        // Strip ```mermaid wrapper.
        var content = block.payload
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count >= 2,
           lines.first?.trimmingCharacters(in: .whitespaces).hasPrefix("```mermaid") == true,
           lines.last?.trimmingCharacters(in: .whitespaces) == "```" {
            content = lines.dropFirst().dropLast().joined(separator: "\n")
        }

        setAccessibilitySource(content)
        let source = content
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let escaped = Self.templateLiteral(content)
        let theme = isDark ? "dark" : "default"
        let (bg, fg) = Self.pageColors(isDark: isDark)

        // Prefer local script if cached, otherwise use the remote URL.
        let scriptSrc: String
        if MermaidRenderingBundle.isAvailable {
            scriptSrc = "mermaid.min.js"
        } else {
            // Keep the CDN-fallback version in lockstep with the version
            // MermaidRenderingBundle caches, or the offline copy and the
            // first-render online copy diverge.
            scriptSrc = MermaidRenderingBundle.cdnURL
            // Kick off the download for next time.
            MermaidRenderingBundle.ensureInstalled { _ in }
        }

        let html = """
        <!DOCTYPE html>
        <html><head><meta charset="utf-8">
        <style>
          html, body { margin:0; padding:0; background:\(bg); color:\(fg);
                       font-family: -apple-system, system-ui, sans-serif;
                       overflow:hidden; }
          body { padding:6px 8px; }
          .qmd-fallback { background:transparent; color:inherit; text-align:left;
                          font-family: ui-monospace, 'SF Mono', monospace;
                          font-size:13px; white-space:pre; }
        </style>
        </head><body>
        <div id="diagram" class="mermaid">\(source)</div>
        <script src="\(scriptSrc)"
                onerror="document.getElementById('diagram').outerHTML =
                          '<pre class=\\'qmd-fallback\\'>' +
                            `\(escaped)`.replace(/&/g,'&amp;').replace(/</g,'&lt;') +
                          '</pre>';
                          if (window.webkit) window.webkit.messageHandlers.height.postMessage(document.body.scrollHeight);"></script>
        <script>
        function tryRender() {
          if (window.mermaid) {
            mermaid.initialize({startOnLoad:false, theme:'\(theme)', securityLevel:'strict'});
            mermaid.run({nodes: [document.getElementById('diagram')]}).then(function() {
              if (window.webkit) window.webkit.messageHandlers.height.postMessage(document.body.scrollHeight);
            }).catch(function(e) {
              document.getElementById('diagram').outerHTML =
                '<pre class="qmd-fallback">' +
                  `\(escaped)`.replace(/&/g,'&amp;').replace(/</g,'&lt;') +
                '</pre>';
              if (window.webkit) window.webkit.messageHandlers.height.postMessage(document.body.scrollHeight);
            });
          } else {
            setTimeout(tryRender, 80);
          }
        }
        tryRender();
        </script>
        </body></html>
        """

        return (html, cacheDir)
    }
}
