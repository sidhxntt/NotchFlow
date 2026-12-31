import AppKit
import CoreGraphics
import Foundation
import WebKit

/// Prints an HTML page to a paginated A4 PDF with WebKit.
///
/// The page is treated as hostile. Its scripts never run, it cannot navigate,
/// and it can load nothing except pictures, fonts and style sheets from its own
/// folder, which are handed to it one by one through a private URL scheme. No
/// request ever reaches the network.
///
/// Pages are cut here rather than by a print operation, which needs a window
/// and a printer's idea of the page: the document is laid out as one long
/// column, the script below finds where it can be cut, and each piece is
/// captured and set inside the margins. The text stays selectable.
enum PDFRenderer {
    static let pageSize = CGSize(width: 595.28, height: 841.89)
    /// 2 cm.
    static let margin: CGFloat = 56.7
    static let contentSize = CGSize(width: pageSize.width - margin * 2, height: pageSize.height - margin * 2)
    static let maximumPages = 2000
    static let timeout: TimeInterval = 120

    static func render(html: String, folder: URL?, to output: URL, job: ConversionJob) throws {
        let pages = try captureSlices(html: html, folder: folder, job: job)
        try job.checkpoint()
        var box = CGRect(origin: .zero, size: pageSize)
        guard let context = CGContext(output as CFURL, mediaBox: &box, nil) else { throw CocoaError(.fileWriteUnknown) }
        for slice in pages {
            try job.checkpoint()
            guard let provider = CGDataProvider(data: slice.data as CFData), let document = CGPDFDocument(provider),
                  let page = document.page(at: 1) else { throw ConversionError.failed("Couldn't lay out this document as a PDF") }
            context.beginPDFPage(nil)
            context.saveGState()
            // PDF measures from the bottom; a short piece still starts at the top.
            context.translateBy(x: margin, y: pageSize.height - margin - slice.height)
            context.drawPDFPage(page)
            context.restoreGState()
            context.endPDFPage()
        }
        context.closePDF()
    }

    /// One page's worth of the column.
    fileprivate struct Slice: Sendable {
        let data: Data
        let height: CGFloat
    }

    /// WebKit lives on the main thread; the conversion's own thread waits.
    private static func captureSlices(html: String, folder: URL?, job: ConversionJob) throws -> [Slice] {
        let pictures = DocumentPictures(folder: folder)
        let result = PageResult()
        let session = SessionHolder()
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard !job.isCancelled else { return result.finish(.failure(ConversionError.cancelled)) }
                let current = PDFSession(html: html, pictures: pictures, progress: { job.report($0) }) { result.finish($0) }
                session.set(current)
                current.start()
            }
        }
        let stop: @Sendable () -> Void = {
            DispatchQueue.main.async { MainActor.assumeIsolated { session.stop() } }
            result.finish(.failure(ConversionError.cancelled))
        }
        return try job.onCancel(stop) { try result.wait() }
    }

    private final class PageResult: @unchecked Sendable {
        private let lock = NSLock()
        private let done = DispatchSemaphore(value: 0)
        private var value: Result<[PDFRenderer.Slice], Error>?

        func finish(_ result: Result<[PDFRenderer.Slice], Error>) {
            let isFirst = lock.withLock { () -> Bool in
                guard value == nil else { return false }
                value = result
                return true
            }
            if isFirst { done.signal() }
        }

        func wait() throws -> [Slice] {
            done.wait()
            return try lock.withLock { value }!.get()
        }
    }

    /// Keeps the session alive while WebKit works, and only on the main actor.
    private final class SessionHolder: @unchecked Sendable {
        @MainActor private var session: PDFSession?
        @MainActor func set(_ session: PDFSession) { self.session = session }
        @MainActor func stop() { session?.stop(); session = nil }
    }
}

@MainActor
private final class PDFSession: NSObject, WKNavigationDelegate {
    private static let scheme = "notchflow-document"
    private static let address = URL(string: "\(scheme)://page/")!

    private let html: String
    private let pictures: DocumentPictures
    private let progress: @Sendable (Double) -> Void
    private let completion: @Sendable (Result<[PDFRenderer.Slice], Error>) -> Void
    private var webView: WKWebView?
    private var slices: [PDFRenderer.Slice] = []
    private var isFinished = false
    private var hasNavigated = false
    private var watchdog: Task<Void, Never>?
    /// Holds itself until it is done; WebKit keeps only weak references.
    private var keepAlive: PDFSession?

    init(html: String, pictures: DocumentPictures, progress: @escaping @Sendable (Double) -> Void,
         completion: @escaping @Sendable (Result<[PDFRenderer.Slice], Error>) -> Void) {
        self.html = html
        self.pictures = pictures
        self.progress = progress
        self.completion = completion
    }

    func start() {
        keepAlive = self
        watchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(PDFRenderer.timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.fail(ConversionError.failed("This document took too long to lay out"))
        }
        // Everything but the private scheme and data: addresses is blocked in
        // the network process too, before a connection could be opened.
        let rules = """
        [{"trigger": {"url-filter": ".*"}, "action": {"type": "block"}},
         {"trigger": {"url-filter": "^\(Self.scheme):"}, "action": {"type": "ignore-previous-rules"}},
         {"trigger": {"url-filter": "^data:"}, "action": {"type": "ignore-previous-rules"}}]
        """
        guard let store = WKContentRuleListStore.default() else { return fail(Self.layoutFailure) }
        store.compileContentRuleList(forIdentifier: "app.notchflow.document", encodedContentRuleList: rules) { [weak self] list, _ in
            MainActor.assumeIsolated {
                guard let self, !self.isFinished else { return }
                guard let list else { return self.fail(Self.layoutFailure) }
                self.load(blocking: list)
            }
        }
    }

    private func load(blocking rules: WKContentRuleList) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.userContentController.add(rules)
        configuration.setURLSchemeHandler(DocumentSchemeHandler(html: html, pictures: pictures), forURLScheme: Self.scheme)
        let view = WKWebView(frame: CGRect(origin: .zero, size: PDFRenderer.contentSize), configuration: configuration)
        view.navigationDelegate = self
        webView = view
        view.load(URLRequest(url: Self.address))
    }

    func stop() { finish(.failure(ConversionError.cancelled)) }

    private func fail(_ error: Error) { finish(.failure(error)) }

    private func finish(_ result: Result<[PDFRenderer.Slice], Error>) {
        guard !isFinished else { return }
        isFinished = true
        watchdog?.cancel()
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView = nil
        completion(result)
        keepAlive = nil
    }

    private static let layoutFailure = ConversionError.failed("Couldn't lay out this document as a PDF")

    // MARK: Navigation

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        // The one page and nothing after it: no frames, refreshes or links.
        let isThePage = action.targetFrame?.isMainFrame == true && action.request.url == Self.address && !hasNavigated
        if isThePage { hasNavigated = true }
        decisionHandler(isThePage ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // Pictures and fonts can still change heights just after the load.
        after(0.35) { $0.paginate() }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(Self.layoutFailure) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail(Self.layoutFailure) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail(Self.layoutFailure) }

    private func after(_ delay: TimeInterval, _ body: @escaping @MainActor @Sendable (PDFSession) -> Void) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !self.isFinished else { return }
            body(self)
        }
    }

    // MARK: Pages

    private func paginate() {
        // This script is ours; only the page's own are switched off.
        webView?.evaluateJavaScript(Self.paginationScript) { [weak self] value, error in
            MainActor.assumeIsolated {
                guard let self, !self.isFinished else { return }
                guard error == nil, let numbers = value as? [NSNumber], numbers.count >= 2 else { return self.fail(Self.layoutFailure) }
                guard numbers.count / 2 <= PDFRenderer.maximumPages else {
                    return self.fail(ConversionError.failed("This document is too long to turn into a PDF"))
                }
                let rectangles = stride(from: 0, to: numbers.count - 1, by: 2).map { index in
                    CGRect(x: 0, y: numbers[index].doubleValue, width: Double(PDFRenderer.contentSize.width),
                           height: max(1, numbers[index + 1].doubleValue))
                }
                self.capture(rectangles)
            }
        }
    }

    private func capture(_ rectangles: [CGRect]) {
        guard let webView, let last = rectangles.last else { return }
        // WebKit only draws what is inside the view, so the view becomes as
        // tall as the document.
        webView.frame.size.height = max(PDFRenderer.contentSize.height, last.maxY.rounded(.up))
        after(0.2) { $0.capture(rectangles, at: 0) }
    }

    private func capture(_ rectangles: [CGRect], at index: Int) {
        guard index < rectangles.count else { return finish(.success(slices)) }
        let configuration = WKPDFConfiguration()
        configuration.rect = rectangles[index]
        webView?.createPDF(configuration: configuration) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self, !self.isFinished else { return }
                switch result {
                case let .success(data):
                    self.slices.append(PDFRenderer.Slice(data: data, height: rectangles[index].height))
                    self.progress(Double(index + 1) / Double(rectangles.count))
                    self.capture(rectangles, at: index + 1)
                case .failure: self.fail(Self.layoutFailure)
                }
            }
        }
    }

    /// Works out where each page starts and how much of it is used. Nothing in
    /// the document moves: a page simply ends early when the next thing on it
    /// would be cut in two. Small blocks, table rows and pictures stay whole, a
    /// heading stays with the text it introduces, and where a paragraph or a
    /// code block has to be split, it is split between two lines.
    private static let paginationScript = """
    (function () {
      var pageHeight = \(Double(PDFRenderer.contentSize.height));
      document.documentElement.style.margin = '0';
      document.body.style.margin = '0';
      var blocks = [], lines = [], budget = 300000;

      function add(list, top, bottom) {
        if (bottom - top > 0.5 && bottom - top <= pageHeight) { list.push([top, bottom]); }
      }

      var elements = document.body.getElementsByTagName('*');
      for (var i = 0; i < elements.length && budget > 0; i++) {
        budget--;
        var el = elements[i];
        var name = el.tagName.toUpperCase();
        var isHeading = /^H[1-6]$/.test(name);
        if (!isHeading && !/^(TABLE|TR|PRE|BLOCKQUOTE|FIGURE|LI|IMG|SVG|HR|P|DT)$/.test(name)) { continue; }
        var rect = el.getBoundingClientRect();
        var top = rect.top + window.scrollY, bottom = rect.bottom + window.scrollY;
        if (isHeading) {
          var next = el.nextElementSibling;
          if (next) { bottom = Math.max(bottom, Math.min(next.getBoundingClientRect().bottom + window.scrollY, bottom + 60)); }
        }
        // A long paragraph may be split; a short one looks lost across a page.
        if (name === 'P' && bottom - top > 120) { continue; }
        add(blocks, top, bottom);
      }

      var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
      var range = document.createRange();
      while (budget > 0 && walker.nextNode()) {
        if (!walker.currentNode.nodeValue.trim()) { continue; }
        range.selectNodeContents(walker.currentNode);
        var rects = range.getClientRects();
        for (var j = 0; j < rects.length; j++) {
          budget--;
          add(lines, rects[j].top + window.scrollY, rects[j].bottom + window.scrollY);
        }
      }

      function byTop(a, b) { return a[0] - b[0]; }
      lines.sort(byTop);
      var everything = lines.concat(blocks).sort(byTop);

      // The highest break at or above `limit` that cuts nothing in `list`.
      function breakAbove(list, start, limit) {
        var low = 0, high = list.length;
        while (low < high) { var middle = (low + high) >> 1; if (list[middle][0] < start) { low = middle + 1; } else { high = middle; } }
        var moved = true;
        while (moved) {
          moved = false;
          for (var k = low; k < list.length && list[k][0] < limit - 0.5; k++) {
            if (list[k][1] > limit + 0.5) { limit = list[k][0]; moved = true; break; }
          }
        }
        return limit;
      }

      var total = Math.max(document.body.scrollHeight, document.documentElement.scrollHeight);
      var pages = [], y = 0;
      while (y < total - 1 && pages.length <= \(PDFRenderer.maximumPages)) {
        var end = Math.min(y + pageHeight, total);
        if (end < total) {
          var better = breakAbove(everything, y, end);
          if (better < y + pageHeight * 0.3) { better = breakAbove(lines, y, end); }
          if (better > y + 1) { end = better; }
        }
        pages.push(y, end - y);
        y = end;
      }
      return pages.length ? pages : [0, 1];
    })();
    """
}

/// Serves the page and the few files it may use.
private final class DocumentSchemeHandler: NSObject, WKURLSchemeHandler {
    private static let allowed = [
        "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp",
        "svg": "image/svg+xml", "heic": "image/heic", "avif": "image/avif", "bmp": "image/bmp", "tif": "image/tiff",
        "tiff": "image/tiff", "css": "text/css", "woff": "font/woff", "woff2": "font/woff2", "ttf": "font/ttf", "otf": "font/otf",
    ]
    private static let policy = "default-src 'none'; img-src 'self' data:; font-src 'self' data:; "
        + "style-src 'self' 'unsafe-inline'; script-src 'none'; frame-src 'none'; form-action 'none'"

    private let html: String
    private let pictures: DocumentPictures

    init(html: String, pictures: DocumentPictures) {
        self.html = html
        self.pictures = pictures
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else { return task.didFailWithError(URLError(.badURL)) }
        let path = url.path(percentEncoded: true).drop { $0 == "/" }
        if path.isEmpty { return respond(task, url, Data(html.utf8), type: "text/html; charset=utf-8") }
        let source = String(path)
        guard let type = Self.allowed[(source as NSString).pathExtension.lowercased()], let data = pictures.data(for: source) else {
            return task.didFailWithError(URLError(.fileDoesNotExist))
        }
        respond(task, url, data, type: type)
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

    private func respond(_ task: any WKURLSchemeTask, _ url: URL, _ data: Data, type: String) {
        let headers = ["Content-Type": type, "Content-Length": "\(data.count)", "Content-Security-Policy": Self.policy]
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else {
            return task.didFailWithError(URLError(.unknown))
        }
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }
}
