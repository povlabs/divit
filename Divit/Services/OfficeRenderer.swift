import WebKit

/// Turns a Word or PowerPoint file into the pages of a PDF, with the system's own reading of Office files in a web
/// view that is never shown and never reaches the web. Why it is done this way, and what it costs, is in
/// `.kalfa/decisions/0050-office-files-are-converted-by-the-web-view.md`.
@MainActor
final class OfficeRenderer: NSObject, WKNavigationDelegate {
    /// How many seconds the web view has for each thing it is asked to do.
    private static let patience = 120

    private let webView: WKWebView
    private var hasNavigated = false
    private var loading: Step<Void>?
    /// Ends whatever the web view is doing now.
    private var stop: ((any Error) -> Void)?
    private var failure: (any Error)?

    /// Opens the file, whose extension has to be the one for its kind: the system goes by it.
    private static func open(_ file: URL) async throws -> OfficeRenderer {
        guard let rules = try? await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "office-files", encodedContentRuleList: #"[{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}}]"#
        ) else { throw OfficeImportError.notConverted }
        let renderer = OfficeRenderer(blocking: rules)
        try await renderer.load(file)
        return renderer
    }

    private init(blocking rules: WKContentRuleList) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // For the file's own scripts. The app's still run.
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.userContentController.add(rules)
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 768), configuration: configuration)
        super.init()
        webView.navigationDelegate = self
    }

    // MARK: Slides

    /// Writes one page for each slide that is shown, each `size` points large. `count` is how many the file says there are.
    static func convertSlides(of file: URL, count: Int, size: CGSize?, to pdf: URL) async throws {
        let renderer = try await open(file)
        let slides = try await renderer.slides()
        guard !slides.isEmpty else { throw OfficeImportError.damaged }
        guard slides.count == count, slides.allSatisfy({ $0.width >= 1 && $0.height >= 1 }),
              let context = CGContext(pdf as CFURL, mediaBox: nil, nil) else { throw OfficeImportError.notConverted }
        for slide in slides {
            let captured = try await renderer.capture(slide)
            // A CSS pixel is 1/96 of an inch, a point 1/72.
            let sheet = CGRect(origin: .zero, size: size ?? CGSize(width: slide.width * 0.75, height: slide.height * 0.75))
            try addPage(of: sheet.size, to: context) { try draw(captured, filling: sheet, in: context) }
        }
        context.closePDF()
    }

    private static func addPage(of size: CGSize, to context: CGContext, draw: () throws -> Void) rethrows {
        var sheet = CGRect(origin: .zero, size: size)
        context.beginPage(mediaBox: &sheet)
        defer { context.endPage() }
        try draw()
    }

    private static func draw(_ captured: Data, filling area: CGRect, in context: CGContext) throws {
        guard let page = CGDataProvider(data: captured as CFData).flatMap(CGPDFDocument.init)?.page(at: 1) else { throw OfficeImportError.notConverted }
        let box = page.getBoxRect(.mediaBox)
        guard box.width > 0, box.height > 0 else { throw OfficeImportError.notConverted }
        context.clip(to: area)
        context.translateBy(x: area.minX, y: area.minY)
        context.scaleBy(x: area.width / box.width, y: area.height / box.height)
        context.translateBy(x: -box.minX, y: -box.minY)
        context.drawPDFPage(page)
    }

    /// Fonts of Word and PowerPoint that the iPad lacks. Without a stand-in their text is set in Times.
    private static let fontStyle = ["Calibri", "Calibri Light", "Aptos", "Aptos Display", "Segoe UI", "Tahoma"].map { name in
        """
        @font-face { font-family: "\(name)"; font-weight: 400; src: local("HelveticaNeue"), local("Helvetica Neue"); }
        @font-face { font-family: "\(name)"; font-weight: 700; src: local("HelveticaNeue-Bold"), local("Helvetica Neue Bold"); }
        """
    }.joined(separator: "\n")

    /// A script that adds rules after the file's own.
    private static func adding(style: String) -> String {
        """
        const style = document.createElement("style");
        style.textContent = `\(style)`;
        document.documentElement.append(style);
        """
    }

    /// Where each slide lies on the one long page the system makes, in CSS pixels, once the fonts are set.
    private func slides() async throws -> [CGRect] {
        let edges: [[Double]] = try await value(of: """
            (() => {
                \(Self.adding(style: Self.fontStyle))
                return Array.from(document.querySelectorAll("div.slide"), slide => {
                    const box = slide.getBoundingClientRect();
                    return [box.left + scrollX, box.top + scrollY, box.right + scrollX, box.bottom + scrollY];
                });
            })()
            """)
        return try edges.map { edge in
            guard edge.count == 4 else { throw OfficeImportError.notConverted }
            // Only the whole pixels inside it: a part of one at an edge would show as a light line along the page.
            let left = edge[0].rounded(.up), top = edge[1].rounded(.up)
            return CGRect(x: left, y: top, width: max(edge[2].rounded(.down) - left, 0), height: max(edge[3].rounded(.down) - top, 0))
        }
    }

    // MARK: Documents

    /// How many times larger than it is laid out a document is captured. Lines lie at parts of a pixel but only whole ones
    /// can be captured, so this keeps what is lost at a cut too thin to see.
    private static let enlargement: CGFloat = 4

    /// Writes the pages of a Word file. The system makes it one long page, without some things that `parts` has.
    static func convertDocument(_ file: URL, parts: WordParts, pageLimit: Int, to pdf: URL) async throws {
        let renderer = try await open(file)
        let layout = try await renderer.repairDocument(with: parts)
        guard layout.width >= 1, layout.height >= 0 else { throw OfficeImportError.notConverted }
        let size = parts.pageSize, area = parts.textArea
        /// Points to a CSS pixel.
        let scale = size.width / layout.width
        let slices = WordPages.pages(height: layout.height, page: area.height / scale, boxes: layout.lines, breaks: layout.breaks)
        guard slices.count <= pageLimit else { throw OfficeImportError.tooLarge }
        guard let context = CGContext(pdf as CFURL, mediaBox: nil, nil) else { throw OfficeImportError.notConverted }
        for slice in slices {
            // Rounded down, so the first line of the next page is never in it.
            let part = CGRect(x: 0, y: 0, width: (layout.width * enlargement).rounded(.down),
                              height: ((slice.upperBound - slice.lowerBound) * enlargement).rounded(.down))
            guard part.height >= 1 else {
                addPage(of: size, to: context) {}
                continue
            }
            let _: Bool = try await renderer.value(of: """
                document.body.style.transformOrigin = "0 0";
                document.body.style.transform = "scale(\(enlargement)) translateY(\(-slice.lowerBound)px)";
                true
                """)
            let captured = try await renderer.capture(part)
            let height = part.height / enlargement * scale
            // A PDF counts from the foot of the page.
            let place = CGRect(x: 0, y: size.height - area.minY - height, width: size.width, height: height)
            try addPage(of: size, to: context) { try draw(captured, filling: place, in: context) }
        }
        context.closePDF()
    }

    /// Where things lie on the long page, in CSS pixels from its top.
    private struct DocumentLayout: Decodable {
        /// As wide as a sheet of paper, margins included, or more if something reaches over its right edge.
        let width: CGFloat
        let height: CGFloat
        /// The top and bottom of each line of text, picture and table row.
        let boxes: [[CGFloat]]
        let breaks: [CGFloat]

        var lines: [ClosedRange<CGFloat>] {
            boxes.compactMap { $0.count == 2 && $0[0] <= $0[1] ? $0[0]...$0[1] : nil }
        }
    }

    /// Puts back what the system left out of the document, then measures it.
    private func repairDocument(with parts: WordParts) async throws -> DocumentLayout {
        let font = String(decoding: try JSONEncoder().encode(parts.fontName), as: UTF8.self)
        let measured: String = try await value(of: #"""
            (() => {
                const body = document.body, outer = document.querySelector("body > div");
                if (!outer) { return null; }
                // The system gives the tables a size of their own.
                \#(Self.adding(style: Self.fontStyle + " table { font-size: inherit; }"))

                // The system makes the outer box as wide as the paper, which tells how many pixels it takes for a point.
                const unit = outer.getBoundingClientRect().width / \#(parts.pageSize.width);
                document.documentElement.style.webkitTextSizeAdjust = "100%";
                body.style.margin = "0";
                body.style.fontSize = `${\#(parts.fontSize) * unit}px`;
                body.style.fontFamily = JSON.stringify(\#(font));
                Object.assign(outer.style, {
                    display: "flow-root", overflow: "visible", padding: "0", minHeight: "0",
                    margin: `0 0 0 ${\#(parts.textArea.minX) * unit}px`, width: `${\#(parts.textArea.width) * unit}px`
                });

                const haveLines = \#(parts.tablesHaveLines), tables = Array.from(outer.querySelectorAll("table"));
                // With another number of tables there is no telling which is which.
                if (tables.length === haveLines.length) {
                    tables.filter((_, index) => haveLines[index]).forEach(table => {
                        for (const row of table.rows) { for (const cell of row.cells) { cell.style.border = "1px solid black"; } }
                    });
                }

                const texts = () => {
                    const walker = document.createTreeWalker(outer, NodeFilter.SHOW_TEXT), found = [];
                    while (walker.nextNode()) { found.push(walker.currentNode); }
                    return found;
                };
                // A page break is a form feed in the text. Inside a table Word ignores it.
                const markers = [];
                for (const text of texts().filter(text => text.data.includes("\f"))) {
                    const isInTable = text.parentElement.closest("table");
                    text.replaceWith(...text.data.split("\f").flatMap((piece, index) => {
                        if (index === 0) { return [piece]; }
                        if (isInTable) { return [" ", piece]; }
                        const marker = document.createElement("span");
                        marker.style.display = "block";
                        marker.style.clear = "both";
                        markers.push(marker);
                        return [marker, piece];
                    }));
                }

                const pictures = "img, svg, object, canvas", edge = outer.getBoundingClientRect().right;
                for (const wide of outer.querySelectorAll(`table, ${pictures}`)) {
                    // What is inside a table shrinks with it.
                    if (wide.parentElement.closest(`table, ${pictures}`)) { continue; }
                    const box = wide.getBoundingClientRect();
                    if (box.right <= edge + 1 || box.left >= edge) { continue; }
                    const scale = (edge - box.left) / box.width;
                    wide.style.transformOrigin = "0 0";
                    wide.style.transform = `scale(${scale})`;
                    // What follows moves up, as the room it takes stays the same.
                    wide.style.marginBottom = `${(scale - 1) * box.height}px`;
                }

                const boxes = [], page = outer.getBoundingClientRect();
                let width = \#(parts.pageSize.width) * unit, height = page.bottom + scrollY;
                const add = (box, inset) => {
                    if (box.width <= 0 || box.height <= 0) { return; }
                    // A little less at the foot, so that rounding doesn't make a box reach into the next one.
                    const top = box.top + inset + scrollY, bottom = Math.max(box.bottom - inset + scrollY - 0.1, top);
                    boxes.push([top, bottom]);
                    width = Math.max(width, box.right + scrollX);
                    height = Math.max(height, bottom);
                };
                const range = document.createRange();
                for (const text of texts()) {
                    // The letters of some fonts are taller than their line, and would seem to overlap the lines around it.
                    const line = parseFloat(getComputedStyle(text.parentElement).lineHeight);
                    range.selectNodeContents(text);
                    for (const box of range.getClientRects()) { add(box, Math.max((box.height - line) / 2, 0) || 0); }
                }
                for (const element of outer.querySelectorAll(`tr, ${pictures}`)) { add(element.getBoundingClientRect(), 0); }
                const breaks = markers.map(marker => marker.getBoundingClientRect().top + scrollY);
                return JSON.stringify({ width, height: breaks.reduce((a, b) => Math.max(a, b), height), boxes, breaks });
            })()
            """#)
        guard let layout = try? JSONDecoder().decode(DocumentLayout.self, from: Data(measured.utf8)) else { throw OfficeImportError.notConverted }
        return layout
    }

    // MARK: The web view

    private func load(_ file: URL) async throws {
        try await ask { (step: Step<Void>) in
            self.loading = step
            self.webView.loadFileURL(file, allowingReadAccessTo: file)
        }
    }

    private func value<Value: Sendable>(of script: String) async throws -> Value {
        try await ask { (step: Step<Value>) in
            self.webView.evaluateJavaScript(script) { value, _ in
                if let value = value as? Value {
                    step.end(.success(value))
                } else {
                    step.end(.failure(OfficeImportError.notConverted))
                }
            }
        }
    }

    /// Part of the page as a PDF of one page, with its text as text.
    private func capture(_ area: CGRect) async throws -> Data {
        try await ask { (step: Step<Data>) in
            let configuration = WKPDFConfiguration()
            configuration.rect = area
            self.webView.createPDF(configuration: configuration) { result in
                if case .success(let data) = result {
                    step.end(.success(data))
                } else {
                    step.end(.failure(OfficeImportError.notConverted))
                }
            }
        }
    }

    /// Has the web view do one thing, and waits for its answer. It may never give one, so the wait also ends when its
    /// process does, when the task is cancelled, and when it has taken too long.
    private func ask<Answer: Sendable>(_ begin: @escaping @MainActor (Step<Answer>) -> Void) async throws -> Answer {
        try Task.checkCancellation()
        if let failure { throw failure }
        // Seconds are counted one by one, so the time the app spends suspended in the background doesn't count.
        let clock = Task { [weak self] in
            for _ in 0..<Self.patience { try await Task.sleep(for: .seconds(1)) }
            self?.fail(OfficeImportError.notConverted)
        }
        defer {
            clock.cancel()
            stop = nil
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let step = Step<Answer>(continuation)
                stop = { step.end(.failure($0)) }
                begin(step)
            }
        } onCancel: {
            Task { @MainActor in self.fail(CancellationError()) }
        }
    }

    private func fail(_ error: any Error) {
        failure = failure ?? error
        stop?(error)
    }

    // MARK: Navigation

    /// Only the file itself is opened, not what a link or a redirect in it leads to.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard !hasNavigated else { return .cancel }
        hasNavigated = true
        return .allow
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading?.end(.success(()))
    }

    /// The system refuses a file it can't read with an error of its own, which says nothing to a person.
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        loading?.end(.failure(OfficeImportError.damaged))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        loading?.end(.failure(OfficeImportError.damaged))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        fail(OfficeImportError.notConverted)
    }
}

/// One thing the web view was asked to do. Only the first end counts.
@MainActor
private final class Step<Answer: Sendable> {
    private var continuation: CheckedContinuation<Answer, any Error>?

    init(_ continuation: CheckedContinuation<Answer, any Error>) {
        self.continuation = continuation
    }

    func end(_ result: Result<Answer, any Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }
}
