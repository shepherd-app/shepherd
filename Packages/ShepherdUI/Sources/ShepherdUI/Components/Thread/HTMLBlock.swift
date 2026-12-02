import SwiftUI
import WebKit

extension EnvironmentValues {
    /// Whether an `html-render` fence draws as a live page. Only an agent's reply turns it on: an issue body or a
    /// repository file is someone else's HTML, and stays code.
    @Entry public var shProseHTML = false
}

/// A page an agent drew in its reply: a finished `html-render` fence in a sandboxed web view, with its title and size
/// under it (ThreadHTMLDiagram, ThreadHTMLInteractive boards). While the fence is open, its code under a "Drawing" line
/// (ThreadHTMLWriting). The sandbox is `SHMermaidBlock`'s (no network, files, storage or navigation) except that the
/// page's own inline scripts run; it falls back to its code when WebKit can't render it. Like a Mermaid chart, the corner
/// button opens it full screen: a fresh copy of the page at the viewer's width, scrolled when it is taller.
struct SHHTMLBlock<Code: View>: View {
    let source: String
    let writing: Bool
    @ViewBuilder let code: () -> Code
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.shDiagramPresentation) private var diagramPresentation
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    @State private var height = SHMermaidMetrics.initialHeight
    @State private var status = SHMermaidStatus.loading
    @State private var expanded = false

    static func renders(language: String?, pages: Bool) -> Bool {
        pages && language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "html-render"
    }

    var body: some View {
        let sh = Color.sh
        if writing {
            VStack(alignment: .leading, spacing: SH.Space.m) {
                caption(title: "Drawing", meta: "html · \(size) so far", glyph: sh.running)
                code()
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                if status == .failed {
                    VStack(alignment: .leading, spacing: SH.Space.m) {
                        Text("Page couldn’t be rendered. Its source is below.")
                            .font(.sh(.caption)).foregroundStyle(sh.textSecondary)
                        code()
                    }
                    .padding(SH.Space.l)
                } else {
                    HTMLWebView(source: source, colors: ThemeStore.shared.theme.variant(dark: colorScheme == .dark).colors,
                                dark: colorScheme == .dark, viewer: false, height: $height, status: $status)
                        .frame(height: height)
                        .accessibilityLabel(Self.title(source) ?? "Page")
                }
                HStack(spacing: SH.Space.m) {
                    caption(title: Self.title(source) ?? "Page", meta: meta, glyph: sh.textSecondary)
                    Spacer(minLength: 0)
                    if status == .ready && canExpand {
                        Button {
                            if let diagramPresentation { diagramPresentation.page = source } else { expanded = true }
                        } label: {
                            // On a phone's width the page's title needs the room more than the word.
                            if compact { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                            else { Label("Full screen", systemImage: "arrow.up.left.and.arrow.down.right") }
                        }
                        .buttonStyle(.sh(.ghost, size: .s))
                        .accessibilityLabel("Open page full screen")
                        .shHelp("Open full screen")
                    }
                }
                    .padding(.horizontal, SH.Space.l).padding(.vertical, SH.Space.m)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(sh.bgRaised)
                    .overlay(alignment: .top) { SHHairline() }
            }
            .background(sh.bgBase)
            .clipShape(RoundedRectangle(cornerRadius: SH.Radius.l))
            .shBorder(sh.lineSubtle, radius: SH.Radius.l)
            #if os(iOS)
            .fullScreenCover(isPresented: $expanded) { SHHTMLViewer(source) { expanded = false } }
            #endif
        }
    }

    private var compact: Bool {
        #if os(iOS)
        sizeClass == .compact
        #else
        false
        #endif
    }

    private var canExpand: Bool {
        #if os(iOS)
        true
        #else
        diagramPresentation != nil
        #endif
    }

    private func caption(title: String, meta: String, glyph: Color) -> some View {
        HStack(spacing: SH.Space.m) {
            Image(systemName: "chevron.left.forwardslash.chevron.right").foregroundStyle(glyph).accessibilityHidden(true)
            Text(title).font(.sh(.ui)).fontWeight(.semibold).foregroundStyle(Color.sh.textPrimary).lineLimit(1)
                .layoutPriority(1) // the size gives way before the name
            Text(meta).font(.sh(.mono)).foregroundStyle(Color.sh.textTertiary).lineLimit(1)
        }
        .font(.sh(.caption))
    }

    private var size: String { Int64(source.utf8.count).formatted(.byteCount(style: .file)) }
    private var meta: String {
        source.range(of: "<script", options: .caseInsensitive) == nil ? "html · \(size)" : "html · \(size) · interactive"
    }

    /// The page's `<title>`, which names the card.
    static func title(_ source: String) -> String? {
        guard let match = source.range(of: #"(?is)<title[^>]*>(.*?)</title>"#, options: .regularExpression) else { return nil }
        let inner = source[match].replacingOccurrences(of: #"(?is)</?title[^>]*>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return inner.isEmpty ? nil : inner
    }

    /// The agent's markup in a body after our head: the policy comes first, so nothing in the page can loosen it; no
    /// network, frames, forms or plugins; inline scripts and styles run. Theme colors are CSS variables the page may use.
    /// In the `viewer` the page scrolls itself instead of growing the block.
    static func document(source: String, colors: ThemeColors, dark: Bool, viewer: Bool = false, revision: String) -> String? {
        guard source.utf8.count <= SHHTMLMetrics.maximumSourceBytes else { return nil }
        return """
        <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; font-src data:; connect-src 'none'; media-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'">
        <style>        :root{color-scheme:\(dark ? "dark" : "light");--bg:\(colors.bgBase);--bg-raised:\(colors.bgRaised);--bg-sunken:\(colors.bgSunken);--text:\(colors.textPrimary);--text-secondary:\(colors.textSecondary);--text-tertiary:\(colors.textTertiary);--line:\(colors.lineSubtle);--line-strong:\(colors.lineStrong);--accent:\(colors.running);--accent-tint:\(colors.runningTint);--done:\(colors.done);--failed:\(colors.failed)}
        html{background:transparent;overflow:\(viewer ? "auto" : "hidden")}body{margin:\(Int(SH.Space.xl))px;font:\(SHTextStyle.body.size)px/1.5 \(SHFonts.sansCSS);color:var(--text);overflow:\(viewer ? "visible" : "hidden")}</style>
        <script>(() => {
          const report = () => window.webkit.messageHandlers.diagram.postMessage({revision:'\(revision)',state:'ready',
            height:Math.ceil(document.body.getBoundingClientRect().bottom + parseFloat(getComputedStyle(document.body).marginBottom))});
          addEventListener('DOMContentLoaded', () => { new ResizeObserver(report).observe(document.body); report(); });
        })();</script></head><body>
        \(source)
        </body></html>
        """
    }
}

/// An agent's page open over the thread, in the image viewer (as `SHMermaidViewer` is for a chart): the page at the room's
/// width, scrolled when taller, pinch to zoom. It is a fresh copy, so what was clicked in the reply does not carry over.
/// Copy takes the source.
public struct SHHTMLViewer: View {
    let source: String
    let close: () -> Void

    public init(_ source: String, close: @escaping () -> Void) {
        self.source = source
        self.close = close
    }

    public var body: some View {
        SHImageViewer(name: SHHTMLBlock<EmptyView>.title(source) ?? "Page",
                      facts: Int64(source.utf8.count).formatted(.byteCount(style: .file)),
                      content: .diagram(AnyView(HTMLCanvas(source: source))), caption: Self.caption,
                      copy: { SHPasteboard.copy(source) }, close: close)
    }

    #if os(macOS)
    static let caption = "Scroll to see more · Pinch to zoom · Esc to close"
    #else
    static let caption = "Scroll to see more · Pinch to zoom"
    #endif
}

/// The page that fills the viewer, or why it cannot.
private struct HTMLCanvas: View {
    let source: String
    @Environment(\.colorScheme) private var colorScheme
    @State private var height = SHMermaidMetrics.initialHeight
    @State private var status = SHMermaidStatus.loading

    var body: some View {
        ZStack {
            HTMLWebView(source: source, colors: ThemeStore.shared.theme.variant(dark: colorScheme == .dark).colors,
                        dark: colorScheme == .dark, viewer: true, height: $height, status: $status)
                .opacity(status == .ready ? 1 : 0)
                .accessibilityLabel(SHHTMLBlock<EmptyView>.title(source) ?? "Page")
            if status != .ready {
                Text(status == .failed ? "Page couldn’t be rendered." : "Rendering page…")
                    .font(.sh(.ui)).foregroundStyle(Color.sh.textSecondary)
            }
        }
    }
}

enum SHHTMLMetrics {
    /// Inline SVG makes pages larger than Mermaid sources; past this the fence stays code.
    static let maximumSourceBytes = 200_000
}

@MainActor
private struct HTMLWebView {
    let source: String
    let colors: ThemeColors
    let dark: Bool
    let viewer: Bool
    @Binding var height: CGFloat
    @Binding var status: SHMermaidStatus

    func makeCoordinator() -> MermaidRenderer { MermaidRenderer() }
    func update(_ renderer: MermaidRenderer) {
        renderer.onStatus = { state, measured in
            status = state
            if let measured {
                if height != measured { SHRenderProbe.scrollEvent("thread.write.L10", "html.height", kind: "layout") }
                height = measured
            }
        }
        renderer.load(key: source + String(describing: colors) + String(dark)) { revision in
            SHHTMLBlock<EmptyView>.document(source: source, colors: colors, dark: dark, viewer: viewer, revision: revision)
        }
    }

    /// Inline the thread scrolls past the page; in the viewer the page scrolls and pinches itself.
    func make(_ renderer: MermaidRenderer) -> WKWebView {
        guard viewer else { return renderer.webView }
        #if os(macOS)
        renderer.webView.allowsMagnification = true
        #else
        renderer.webView.scrollView.isScrollEnabled = true
        renderer.webView.scrollView.pinchGestureRecognizer?.isEnabled = true
        #endif
        return renderer.webView
    }
}

#if os(macOS)
extension HTMLWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { make(context.coordinator) }
    func updateNSView(_ view: WKWebView, context: Context) { update(context.coordinator) }
    static func dismantleNSView(_ view: WKWebView, coordinator: MermaidRenderer) { coordinator.stop() }
}
#else
extension HTMLWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { make(context.coordinator) }
    func updateUIView(_ view: WKWebView, context: Context) { update(context.coordinator) }
    static func dismantleUIView(_ view: WKWebView, coordinator: MermaidRenderer) { coordinator.stop() }
}
#endif
