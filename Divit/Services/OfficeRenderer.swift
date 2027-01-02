import WebKit

/// Turns the slides of a PowerPoint file into the pages of a PDF, with the system's own reading of Office files in a web
/// view that is never shown and never reaches the web. Why it is done this way, and what it costs, is in
/// `.kalfa/decisions/0000-office-files-are-converted-by-the-web-view.md`.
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
    /// The file's extension has to be the one for its kind: the system goes by it.
    static func convertSlides(of file: URL, count: Int, size: CGSize?, to pdf: URL) async throws {
        guard let rules = try? await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "office-files", encodedContentRuleList: #"[{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}}]"#
        ) else { throw OfficeImportError.notConverted }
        let renderer = OfficeRenderer(blocking: rules)
        try await renderer.load(file)
        let slides = try await renderer.slides()
        guard !slides.isEmpty else { throw OfficeImportError.damaged }
        guard slides.count == count, slides.allSatisfy({ $0.width >= 1 && $0.height >= 1 }),
              let context = CGContext(pdf as CFURL, mediaBox: nil, nil) else { throw OfficeImportError.notConverted }
        for slide in slides {
            let captured = try await renderer.capture(slide)
            // A CSS pixel is 1/96 of an inch, a point 1/72.
            try draw(captured, filling: size ?? CGSize(width: slide.width * 0.75, height: slide.height * 0.75), in: context)
        }
        context.closePDF()
    }

    private static func draw(_ captured: Data, filling size: CGSize, in context: CGContext) throws {
        guard let page = CGDataProvider(data: captured as CFData).flatMap(CGPDFDocument.init)?.page(at: 1) else { throw OfficeImportError.notConverted }
        let box = page.getBoxRect(.mediaBox)
        guard box.width > 0, box.height > 0 else { throw OfficeImportError.notConverted }
        var sheet = CGRect(origin: .zero, size: size)
        context.beginPage(mediaBox: &sheet)
        context.scaleBy(x: size.width / box.width, y: size.height / box.height)
        context.translateBy(x: -box.minX, y: -box.minY)
        context.drawPDFPage(page)
        context.endPage()
    }

    /// Fonts of Word and PowerPoint that the iPad lacks. Without a stand-in their text is set in Times.
    private static let fontStyle = ["Calibri", "Calibri Light", "Aptos", "Aptos Display", "Segoe UI", "Tahoma"].map { name in
        """
        @font-face { font-family: "\(name)"; font-weight: 400; src: local("HelveticaNeue"), local("Helvetica Neue"); }
        @font-face { font-family: "\(name)"; font-weight: 700; src: local("HelveticaNeue-Bold"), local("Helvetica Neue Bold"); }
        """
    }.joined(separator: "\n")

    /// Where each slide lies on the one long page the system makes, in CSS pixels, once the fonts are set.
    private func slides() async throws -> [CGRect] {
        let edges = try await numbers(from: """
            (() => {
                const style = document.createElement("style");
                style.textContent = `\(Self.fontStyle)`;
                document.documentElement.append(style);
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

    // MARK: The web view

    private func load(_ file: URL) async throws {
        try await ask { (step: Step<Void>) in
            self.loading = step
            self.webView.loadFileURL(file, allowingReadAccessTo: file)
        }
    }

    private func numbers(from script: String) async throws -> [[Double]] {
        try await ask { (step: Step<[[Double]]>) in
            self.webView.evaluateJavaScript(script) { value, _ in
                if let numbers = value as? [[Double]] {
                    step.end(.success(numbers))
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
