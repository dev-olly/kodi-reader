import EpubKit
import Foundation
import Observation
import PDFKit
import WebKit

#if os(macOS)
import AppKit
#endif

/// A live text selection, positioned so the app can anchor a popover to it.
public struct ReaderSelection: Equatable, Sendable {
    public var text: String
    public var locator: Locator
    /// Viewport coordinates of the selection's last rect.
    public var rect: CGRect
}

/// Neighboring paragraphs around a locator, used to give Ask AI more context.
public struct ReaderSurroundingPassage: Equatable, Sendable {
    public var before: String
    public var quote: String
    public var after: String

    public init(before: String = "", quote: String = "", after: String = "") {
        self.before = before
        self.quote = quote
        self.after = after
    }
}

/// Spoken text with its exact source range, independent of saved annotations.
public struct ReaderNarrationPassage: Codable, Equatable, Sendable {
    public let text: String
    public let locator: Locator
    /// Normalized chapter UTF-16 interval shared with mobile, end exclusive.
    public let offset: Int
    public let endOffset: Int
}

/// The entire chapter stays seekable, even when listening starts partway through it.
public struct ReaderNarrationChapter: Decodable, Equatable, Sendable {
    public let passages: [ReaderNarrationPassage]
    public let index: Int
    public let language: String?

    public func cursor(at index: Int, fraction: Double) -> ListeningCursor? {
        guard passages.indices.contains(index), fraction.isFinite else { return nil }
        let passage = passages[index]
        return ListeningCursor(spineIndex: passage.locator.spineIndex, index: index, offset: passage.offset,
                               endOffset: passage.endOffset, fraction: min(1, max(0, fraction)))
    }

    /// Mobile splits at page boundaries. Preserve an exact audio fraction when
    /// possible, otherwise map the spoken point into the new passage interval.
    public func target(for cursor: ListeningCursor) -> (index: Int, fraction: Double)? {
        guard cursor.isValid, let first = passages.first, first.locator.spineIndex == cursor.spineIndex else { return nil }
        let fraction = cursor.fraction ?? 0
        guard let offset = cursor.offset else {
            // Old Mac bookmarks store an exact DOM anchor. A chapter opened
            // from that anchor splits the passage at this precise position.
            if let start = cursor.start, let match = passages.firstIndex(where: { $0.locator.start == start }) {
                return (match, fraction)
            }
            return (min(cursor.index, passages.count - 1), fraction)
        }
        func containing(_ point: Double) -> Int {
            var low = 0, high = passages.count - 1
            while low < high {
                let middle = (low + high) / 2
                if Double(passages[middle].endOffset) <= point { low = middle + 1 }
                else { high = middle }
            }
            return low
        }
        let initial = containing(Double(offset))
        if passages[initial].offset == offset, passages[initial].endOffset == cursor.endOffset {
            return (initial, fraction)
        }
        let point = Double(offset) + Double((cursor.endOffset ?? offset) - offset) * fraction
        let index = containing(point)
        let passage = passages[index]
        let relative = (point - Double(passage.offset)) / Double(max(1, passage.endOffset - passage.offset))
        return (index, min(1, max(0, relative)))
    }
}

/// Drives the web view: loads spine documents, moves between pages and
/// chapters, tracks position, and relays selections and highlights.
@Observable
public final class ReaderController {
    // MARK: - Observable state

    public private(set) var book: EPUBBook?
    public private(set) var pdfBook: PDFBook?
    public private(set) var spineIndex: Int = 0
    public private(set) var page: Int = 0
    public private(set) var pageCount: Int = 1
    public private(set) var chapterTitle: String?
    /// Progress through the whole book, 0 to 1.
    public private(set) var progress: Double = 0
    public private(set) var isLoading: Bool = false
    public private(set) var chapterLoadFailed = false
    public private(set) var selection: ReaderSelection?
    public private(set) var annotations: [Annotation] = []
    public private(set) var reminders: [ResearchReminder] = []
    /// Focused research controls own Space and navigation keys until focus leaves.
    public private(set) var isReminderBadgeFocused = false
    public private(set) var errorMessage: String?
    public private(set) var visiblePageRange: ClosedRange<Int> = 0...0
    public private(set) var isPlacingReadingMarker = false
    public private(set) var isReferenceNavigationInProgress = false
    public var canReturnFromReference: Bool { !referenceHistory.isEmpty }
    public var referenceReturnChapterTitle: String? { referenceHistory.last?.chapterTitle }
    /// A single durable place to resume, independent of automatic progress.
    public var readingMarker: Locator? {
        didSet { pushReadingMarker() }
    }
    /// Space needed to retain the current text columns while a workspace is open.
    public private(set) var workspaceMinimumWidth: Double = 0
    @ObservationIgnored private var workspaceLayout: [String: Any]?

    public var isPDF: Bool { pdfBook != nil }
    public var canNavigateSections: Bool {
        guard let pdfBook else { return true }
        return pdfBook.outline.flatMap(\.flattened).contains { $0.destination != nil }
    }

    public var settings: ReaderSettings {
        didSet {
            guard settings != oldValue else { return }
            onSettingsChanged?(settings)
            if settings.affectsPageLayout(relativeTo: oldValue) {
                applySettings()
            }
        }
    }

    // MARK: - Callbacks

    /// Fires as the reader moves, so the app can persist the position.
    public var onPositionChanged: ((Locator) -> Void)?
    public var onSettingsChanged: ((ReaderSettings) -> Void)?
    /// Fires when a highlight is clicked, with viewport coordinates.
    public var onHighlightActivated: ((UUID, CGRect) -> Void)?
    /// Fires when a research icon is clicked, with top-left viewport coordinates.
    public var onReminderActivated: ((UUID, CGRect) -> Void)?
    /// Fires after highlights are painted, with resolve/repair/orphan results.
    public var onAnchorsResolved: (([AnchorResolution]) -> Void)?
    /// Fires when an external web link is tapped, so the app can open it in-app.
    public var onExternalLink: ((URL) -> Void)?
    public var onReadingMarkerPlaced: ((Locator) -> Void)?
    public var onReferenceNavigationWillBegin: (() -> Void)?

    // MARK: - Private

    @ObservationIgnored private var webView: WKWebView?
    @ObservationIgnored private var narrationLocator: Locator?
    @ObservationIgnored private var narrationFraction = 0.0
    @ObservationIgnored private var narrationFollows = false
    private struct ReferenceReturnPoint {
        let id = UUID()
        let locator: Locator
        let chapterTitle: String?
    }
    private enum ReferenceNavigation {
        case following(ReferenceReturnPoint)
        case returning(ReferenceReturnPoint)
        case rollback(ReferenceReturnPoint)
    }
    private var referenceHistory: [ReferenceReturnPoint] = []
    @ObservationIgnored private var referenceNavigation: ReferenceNavigation?
    @ObservationIgnored private var referenceNavigationID = UUID()
    @ObservationIgnored private var documentID = UUID().uuidString
    @ObservationIgnored private var chapterNavigation: WKNavigation?
    @ObservationIgnored private var chapterTimeout: DispatchWorkItem?
    @ObservationIgnored private var pdfView: PDFView?
    @ObservationIgnored private var pdfObserverTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var pdfHighlightAnnotations: [UUID: [PDFAnnotation]] = [:]
    @ObservationIgnored private var pdfLinkProxy: PDFLinkProxy?
    @ObservationIgnored private var pdfReadingMarkerAnnotation: PDFAnnotation?
    @ObservationIgnored private var pendingPDFLineStartClick: (point: CGPoint, locator: Locator)?
    @ObservationIgnored private var pendingPDFMarkerCommit: DispatchWorkItem?
    @ObservationIgnored private var pdfMarkerCommitGeneration = 0
    #if os(macOS)
    @ObservationIgnored private var pdfReadingMarkerMonitor: Any?
    @ObservationIgnored private var pdfReminderButtons: [UUID: ResearchReminderPDFButton] = [:]
    #endif
    @ObservationIgnored private var schemeHandler: EPUBSchemeHandler?
    @ObservationIgnored private var messageProxy: MessageProxy?
    @ObservationIgnored private var navigationProxy: NavigationProxy?
    /// Applied once the freshly loaded document reports itself ready.
    @ObservationIgnored private var pendingPosition: TextPosition?
    @ObservationIgnored private var pendingFragment: String?
    @ObservationIgnored private var pendingGoToEnd = false
    /// Resize restore pin, kept across spine reloads while Draw is expanded.
    @ObservationIgnored private var pinnedRestorePosition: TextPosition?
    /// A `start` that arrived before the web view existed.
    @ObservationIgnored private var pendingStart: Locator?
    @ObservationIgnored private var hasStarted = false
    /// Fraction of the book each spine item accounts for, by byte size.
    @ObservationIgnored private var spineWeights: [Double] = []
    @ObservationIgnored private var spineOffsets: [Double] = []
    @ObservationIgnored private var viewportWidth: Double = 900
    @ObservationIgnored private var viewportHeight: Double = 0
    @ObservationIgnored private var viewportRelayoutWork: DispatchWorkItem?

    public init(settings: ReaderSettings = ReaderSettings()) {
        self.settings = settings
    }

    // MARK: - Web view lifecycle

    /// Builds the web view for a book. Called once per opened book.
    /// Builds the web view for a book, or returns the existing one.
    ///
    /// SwiftUI calls `makeNSView` several times while a `NavigationSplitView`
    /// settles its layout, and building a fresh web view each time would throw
    /// away the loaded chapter and reading position.
    public func makeWebView(for book: EPUBBook) -> WKWebView {
        if let existing = webView, self.book?.bookID == book.bookID {
            #if os(macOS)
            existing.identifier = ReaderKeyTarget.pageWebViewIdentifier
            #endif
            return existing
        }
        let replacingDocument = self.book != nil || pdfBook != nil
        tearDownViews()
        if replacingDocument { reminders = [] }
        self.book = book
        pdfBook = nil
        computeSpineWeights(for: book)

        let handler = EPUBSchemeHandler(book: book)
        schemeHandler = handler

        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(handler, forURLScheme: EPUBSchemeHandler.scheme)
        configuration.suppressesIncrementalRendering = true

        let proxy = MessageProxy(controller: self)
        messageProxy = proxy
        configuration.userContentController.add(proxy, name: "reader")

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.allowsMagnification = false
        #if os(macOS)
        webView.identifier = ReaderKeyTarget.pageWebViewIdentifier
        webView.setValue(false, forKey: "drawsBackground")
        #endif

        let navigation = NavigationProxy(controller: self)
        navigationProxy = navigation
        webView.navigationDelegate = navigation

        self.webView = webView
        applyWebViewChromeColors()

        if let target = pendingStart {
            pendingStart = nil
            loadSpineItem(index: target.spineIndex, position: target.start)
        }
        return webView
    }

    /// Builds the native PDF view, or returns the existing instance.
    public func makePDFView(for book: PDFBook) -> PDFView {
        if let existing = pdfView, pdfBook?.bookID == book.bookID { return existing }
        let replacingDocument = self.book != nil || pdfBook != nil
        tearDownViews()
        if replacingDocument { reminders = [] }
        pdfBook = book
        self.book = nil

        let view = PDFView(frame: .zero)
        #if os(macOS)
        view.identifier = ReaderKeyTarget.pageWebViewIdentifier
        #endif
        view.document = book.document
        let linkProxy = PDFLinkProxy(controller: self)
        pdfLinkProxy = linkProxy
        view.delegate = linkProxy
        view.displayDirection = .horizontal
        view.displaysPageBreaks = true
        view.displaysAsBook = true
        view.autoScales = true
        pdfView = view
        installPDFObservers(on: view)
        installPDFReadingMarkerInput()
        configurePDFLayout()

        if hasStarted {
            startPDF(at: pendingStart)
            pendingStart = nil
        }
        return view
    }

    public func tearDown() {
        viewportRelayoutWork?.cancel()
        viewportRelayoutWork = nil
        workspaceLayout = nil
        workspaceMinimumWidth = 0
        tearDownViews()
        book = nil
        pdfBook = nil
        reminders = []
    }

    private func tearDownViews() {
        chapterTimeout?.cancel()
        chapterTimeout = nil
        chapterNavigation = nil
        isLoading = false
        chapterLoadFailed = false
        dismissReferenceHistory()
        narrationLocator = nil
        narrationFraction = 0
        narrationFollows = false
        isReminderBadgeFocused = false
        cancelReadingMarkerPlacement()
        if let marker = pdfReadingMarkerAnnotation { marker.page?.removeAnnotation(marker) }
        pdfReadingMarkerAnnotation = nil
        #if os(macOS)
        pdfReminderButtons.values.forEach { $0.removeFromSuperview() }
        pdfReminderButtons.removeAll()
        if let pdfReadingMarkerMonitor { NSEvent.removeMonitor(pdfReadingMarkerMonitor) }
        pdfReadingMarkerMonitor = nil
        #endif
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "reader")
        webView?.navigationDelegate = nil
        webView = nil
        messageProxy = nil
        navigationProxy = nil
        schemeHandler = nil
        pdfObserverTokens.forEach(NotificationCenter.default.removeObserver)
        pdfObserverTokens.removeAll()
        pdfHighlightAnnotations.removeAll()
        pdfView?.delegate = nil
        pdfLinkProxy = nil
        pdfView = nil
    }

    /// Records the current size so margins and column widths track the window,
    /// then re-pages once layout has settled.
    public func updateViewport(width: Double, height: Double = 0) {
        guard width > 0 else { return }
        let widthChanged = abs(width - viewportWidth) > 1
        let heightChanged = height > 0 && abs(height - viewportHeight) > 1
        guard widthChanged || heightChanged else { return }
        viewportWidth = width
        if height > 0 { viewportHeight = height }

        if pdfView != nil {
            configurePDFLayout()
            return
        }

        guard hasStarted, webView != nil else { return }
        scheduleViewportRelayout()
    }

    private func scheduleViewportRelayout() {
        viewportRelayoutWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.applySettings()
        }
        viewportRelayoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09, execute: work)
    }

    // MARK: - Opening content

    /// Begins reading at a saved position.
    ///
    /// SwiftUI may run the caller's `task` before the representable has built
    /// the web view, so the request is held and replayed from `makeWebView`
    /// rather than being dropped.
    public func start(at locator: Locator?, annotations: [Annotation]) {
        self.annotations = annotations

        // The view's task modifier can fire repeatedly; only the first start
        // should load, or every layout pass would reset the reader.
        guard !hasStarted else { return }
        hasStarted = true

        let target = locator ?? (pdfBook == nil ? .startOfBook() : .pdfPage(0))
        if pdfBook != nil {
            startPDF(at: target)
            return
        }
        guard webView != nil else {
            pendingStart = target
            return
        }
        loadSpineItem(index: target.spineIndex, position: target.start)
    }

    public func retryChapter() {
        guard chapterLoadFailed else { return }
        loadSpineItem(index: spineIndex, position: pendingPosition,
                      fragment: pendingFragment, goToEnd: pendingGoToEnd)
    }

    private func loadSpineItem(
        index: Int,
        position: TextPosition? = nil,
        fragment: String? = nil,
        goToEnd: Bool = false
    ) {
        guard let book, let webView else { return }
        let order = book.publication.readingOrder
        guard order.indices.contains(index) else { return }

        // Drop any live selection chip before the document changes.
        cancelReadingMarkerPlacement()
        clearSelection()
        isReminderBadgeFocused = false
        evaluate("__reader.setReminders([])")

        chapterTimeout?.cancel()
        chapterLoadFailed = false
        isLoading = true
        // A manual chapter jump (including a reference or its return) owns
        // the viewport until the player explicitly requests following again.
        narrationFollows = false
        errorMessage = nil
        documentID = UUID().uuidString
        spineIndex = index
        chapterTitle = book.chapterTitle(forSpineIndex: index)
        pendingPosition = position
        pendingFragment = fragment
        pendingGoToEnd = goToEnd

        let url = EPUBSchemeHandler.url(forArchivePath: order[index].path)
        chapterNavigation = webView.load(URLRequest(url: url))
        // A document can finish navigating without ever booting the reader.
        // Only the matching chapter's ready message completes startup.
        let timeout = DispatchWorkItem { [weak self, documentID] in
            guard let self, self.documentID == documentID, self.isLoading else { return }
            self.reportLoadFailure("This chapter took too long to open.")
        }
        chapterTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: timeout)
    }

    // MARK: - Navigation

    public func nextPage() {
        guard !isReferenceNavigationInProgress else { return }
        if let pdfView {
            clearSelection()
            pdfView.goToNextPage(nil)
            handlePDFPageChanged()
            return
        }
        evaluate("__reader.nextPage()") { [weak self] result in
            guard let self, (result as? Bool) == false else { return }
            self.goToNextChapter()
        }
    }

    public func previousPage() {
        guard !isReferenceNavigationInProgress else { return }
        if let pdfView {
            clearSelection()
            pdfView.goToPreviousPage(nil)
            handlePDFPageChanged()
            return
        }
        evaluate("__reader.previousPage()") { [weak self] result in
            guard let self, (result as? Bool) == false else { return }
            self.goToPreviousChapter()
        }
    }

    public func goToNextChapter() {
        guard !isReferenceNavigationInProgress else { return }
        if pdfBook != nil {
            goToAdjacentPDFOutline(forward: true)
            return
        }
        guard let book else { return }
        let next = spineIndex + 1
        guard next < book.publication.readingOrder.count else { return }
        loadSpineItem(index: next)
    }

    public func goToPreviousChapter() {
        guard !isReferenceNavigationInProgress else { return }
        if pdfBook != nil {
            goToAdjacentPDFOutline(forward: false)
            return
        }
        let previous = spineIndex - 1
        guard previous >= 0 else { return }
        // Entering from the right should land on that chapter's last page.
        loadSpineItem(index: previous, goToEnd: true)
    }

    public func go(to entry: TOCEntry) {
        guard !isReferenceNavigationInProgress else { return }
        guard let book, let index = book.publication.spineIndex(forPath: entry.path) else { return }
        if index == spineIndex, let fragment = entry.fragment {
            evaluate("__reader.goToFragment(\(jsString(fragment)), true)")
        } else {
            loadSpineItem(index: index, fragment: entry.fragment)
        }
    }

    public func go(to destination: DocumentDestination) {
        guard !isReferenceNavigationInProgress else { return }
        switch destination {
        case .epub(let path, let fragment):
            go(to: TOCEntry(title: "", path: path, fragment: fragment))
        case .pdf(let pageIndex, let x, let y):
            goToPDFPage(pageIndex, point: x.flatMap { px in y.map { CGPoint(x: px, y: $0) } })
        }
    }

    public func go(to locator: Locator) {
        guard !isReferenceNavigationInProgress else { return }
        if locator.kind == .pdf {
            goToPDFPage(locator.spineIndex, point: pdfDestinationPoint(for: locator))
            return
        }
        if locator.spineIndex == spineIndex {
            evaluate("__reader.goToPosition(\(json(locator.start)), true)")
        } else {
            loadSpineItem(index: locator.spineIndex, position: locator.start)
        }
    }

    /// Restore the most recent reference origin without adding another history entry.
    public func returnFromReference() {
        guard book != nil, !isLoading, !isReferenceNavigationInProgress,
              let point = referenceHistory.last else { return }
        beginReferenceNavigation(.returning(point))
        if point.locator.spineIndex == spineIndex {
            restoreReferencePosition(point.locator.start)
        } else {
            loadSpineItem(index: point.locator.spineIndex, position: point.locator.start)
        }
    }

    /// Reference history belongs only to the currently open book session.
    public func dismissReferenceHistory() {
        referenceHistory = []
        endReferenceNavigation()
    }

    private func beginReferenceNavigation(_ navigation: ReferenceNavigation) {
        referenceNavigationID = UUID()
        referenceNavigation = navigation
        isReferenceNavigationInProgress = true
    }

    private func endReferenceNavigation() {
        referenceNavigationID = UUID()
        referenceNavigation = nil
        isReferenceNavigationInProgress = false
    }

    private func rememberReferenceOrigin(_ point: ReferenceReturnPoint) {
        if let last = referenceHistory.last,
           last.locator.spineIndex == point.locator.spineIndex,
           last.locator.start == point.locator.start { return }
        referenceHistory.append(point)
        if referenceHistory.count > 32 { referenceHistory.removeFirst(referenceHistory.count - 32) }
    }

    private func restoreReferencePosition(_ position: TextPosition) {
        let operationID = referenceNavigationID
        evaluate("__reader.restoreReferencePosition(\(json(position)))") { [weak self] result in
            guard let self, self.referenceNavigationID == operationID else { return }
            if result as? Bool == true {
                if case .returning(let point) = self.referenceNavigation,
                   self.referenceHistory.last?.id == point.id {
                    self.referenceHistory.removeLast()
                }
            } else {
                if case .rollback(let point) = self.referenceNavigation { self.rememberReferenceOrigin(point) }
                self.errorMessage = "Couldn’t return to the original passage. Try again."
            }
            self.endReferenceNavigation()
        }
    }

    /// Jumps to a fraction of the whole book, for the progress slider.
    public func seek(toProgress target: Double) {
        guard !isReferenceNavigationInProgress else { return }
        if let pdfBook {
            let index = Int((min(max(target, 0), 1) * Double(max(0, pdfBook.pageCount - 1))).rounded())
            goToPDFPage(index)
            return
        }
        guard let book else { return }
        let clamped = min(max(target, 0), 1)
        let count = book.publication.readingOrder.count
        guard count > 0 else { return }

        var index = spineOffsets.lastIndex { $0 <= clamped } ?? 0
        index = min(index, count - 1)

        let start = spineOffsets[index]
        let weight = spineWeights[index]
        let withinChapter = weight > 0 ? (clamped - start) / weight : 0

        if index == spineIndex {
            evaluate("__reader.goToPage(Math.round((__reader.state().pageCount - 1) * \(withinChapter)), false)")
        } else {
            loadSpineItem(index: index)
        }
    }

    // MARK: - Annotations

    /// The next text click places the marker; pressing the shortcut again cancels.
    public func toggleReadingMarkerPlacement() {
        pendingPDFLineStartClick = nil
        cancelPendingPDFMarkerCommit()
        guard hasStarted, !isLoading, webView != nil || pdfView != nil else { return }
        if isPlacingReadingMarker {
            cancelReadingMarkerPlacement()
        } else {
            clearSelection()
            isPlacingReadingMarker = true
            evaluate("__reader.setReadingMarkerPlacement(true)")
        }
    }

    public func cancelReadingMarkerPlacement() {
        pendingPDFLineStartClick = nil
        cancelPendingPDFMarkerCommit()
        guard isPlacingReadingMarker else { return }
        isPlacingReadingMarker = false
        evaluate("__reader.setReadingMarkerPlacement(false)")
    }

    private func placeReadingMarker(_ locator: Locator) {
        cancelReadingMarkerPlacement()
        readingMarker = locator
        onReadingMarkerPlaced?(locator)
    }

    private func pushReadingMarker() {
        if pdfView != nil {
            pushPDFReadingMarker()
        } else if let marker = readingMarker, marker.kind == .epub, marker.spineIndex == spineIndex {
            evaluate("__reader.setReadingMarker({start: \(json(marker.start))})")
        } else {
            evaluate("__reader.setReadingMarker(null)")
        }
    }

    public func setAnnotations(_ annotations: [Annotation]) {
        self.annotations = annotations
        if pdfView != nil {
            pushPDFHighlights()
        } else {
            pushHighlights()
        }
        pushReminders()
    }

    /// Reminder icons are independent of highlights and never create or recolor one.
    public func setReminders(_ reminders: [ResearchReminder]) {
        self.reminders = reminders
        pushReminders()
    }

    public func clearSelection() {
        selection = nil
        if let pdfView {
            pdfView.clearSelection()
        } else {
            evaluate("__reader.clearSelection()")
        }
    }

    /// Read the loaded EPUB section from the viewport without changing reading progress.
    @MainActor
    public func narrationTextFromViewport() async -> String? {
        await narrationPassages()?.map(\.text).joined(separator: "\n\n")
    }

    @MainActor
    public func narrationPassages(selection: ReaderSelection? = nil, from locator: Locator? = nil, fromChapterStart: Bool = false) async -> [ReaderNarrationPassage]? {
        guard let chapter = await extractNarration(from: selection?.locator ?? locator,
                                                   end: selection?.locator.end,
                                                   fromChapterStart: fromChapterStart) else { return nil }
        return Array(chapter.passages.dropFirst(chapter.index))
    }

    /// Start at the supplied anchor, the beginning of the chapter, or the first visible word.
    @MainActor
    public func narrationChapter(from locator: Locator? = nil, fromChapterStart: Bool = false) async -> ReaderNarrationChapter? {
        await extractNarration(from: locator, end: nil, fromChapterStart: fromChapterStart)
    }

    @MainActor
    private func extractNarration(from locator: Locator?, end: TextPosition?, fromChapterStart: Bool) async -> ReaderNarrationChapter? {
        guard book != nil, let webView else { return nil }
        let chapter = spineIndex
        if let locator, locator.kind != .epub || locator.spineIndex != chapter { return nil }
        let document = documentID
        while isLoading && document == documentID && self.webView === webView {
            do { try await Task.sleep(for: .milliseconds(25)) }
            catch { return nil }
        }
        guard !Task.isCancelled, !chapterLoadFailed, !isLoading, document == documentID, self.webView === webView else { return nil }
        let start = locator.map { json($0.start) } ?? "null"
        let end = end.map { json($0) } ?? "null"
        // The WebContent process can stop responding after the page is ready.
        // End the wait on cancellation or timeout and discard late callbacks.
        let (results, completion) = AsyncStream<String>.makeStream()
        let timeout = DispatchWorkItem { completion.finish() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: timeout)
        defer { timeout.cancel() }
        evaluate("__reader.narrationChapter(\(chapter), \(start), \(end), \(fromChapterStart))") { result in
            if let string = result as? String { completion.yield(string) }
            completion.finish()
        }
        var iterator = results.makeAsyncIterator()
        guard let string = await iterator.next(), !Task.isCancelled, !chapterLoadFailed,
              !isLoading, document == documentID, self.webView === webView,
              let value = try? JSONDecoder().decode(ReaderNarrationChapter.self, from: Data(string.utf8)),
              value.index == 0 || value.passages.indices.contains(value.index) else { return nil }
        return value
    }

    @MainActor
    public static func narrationPassages(in book: EPUBBook, chapter: Int) async throws -> [ReaderNarrationPassage] {
        try await narrationChapter(in: book, chapter: chapter).passages
    }

    /// Prepare a saved position or following chapter without moving the displayed book.
    @MainActor
    public static func narrationChapter(in book: EPUBBook, chapter: Int, from locator: Locator? = nil) async throws -> ReaderNarrationChapter {
        try Task.checkCancellation()
        guard book.publication.readingOrder.indices.contains(chapter) else { throw URLError(.badURL) }
        let source = ReaderController()
        defer { source.tearDown() }
        let view = source.makeWebView(for: book)
        view.frame = CGRect(x: 0, y: 0, width: 900, height: 700)
        source.updateViewport(width: 900, height: 700)
        source.start(at: Locator(spineIndex: chapter, start: TextPosition(elementPath: [], offset: 0)), annotations: [])
        let result = await source.narrationChapter(from: locator, fromChapterStart: true)
        try Task.checkCancellation()
        guard let result, source.errorMessage == nil else {
            throw URLError(.cannotDecodeContentData)
        }
        return result
    }

    public func showNarrationPassage(_ locator: Locator?, follow: Bool = false) {
        if locator != narrationLocator { narrationFraction = 0 }
        narrationLocator = locator
        if let locator, follow, locator.spineIndex != spineIndex {
            go(to: locator)
        }
        narrationFollows = follow
        if !isLoading { pushNarrationRange() }
    }

    /// Fraction of the current passage. Keep the latest position while WebKit changes chapters.
    public func updateNarrationProgress(_ fraction: Double) {
        guard fraction.isFinite, let narrationLocator else { return }
        narrationFraction = min(1, max(0, fraction))
        guard !isLoading, narrationLocator.spineIndex == spineIndex else { return }
        evaluate("__reader.narrationProgress(\(narrationFraction))")
    }

    private func pushNarrationRange() {
        guard let locator = narrationLocator, locator.spineIndex == spineIndex,
              let data = try? JSONEncoder().encode(locator), let json = String(data: data, encoding: .utf8) else {
            evaluate("__reader.setNarrationRange(null, false)")
            return
        }
        evaluate("__reader.setNarrationRange(\(json), \(narrationFollows), \(narrationFraction))")
    }

    /// A few paragraphs around `locator`, capped so prompts stay small.
    public func extractSurroundingPassage(
        from locator: Locator,
        completion: @escaping (ReaderSurroundingPassage) -> Void
    ) {
        if locator.kind == .pdf {
            completion(pdfSurroundingPassage(for: locator))
            return
        }
        let start = json(locator.start)
        let end = json(locator.end ?? locator.start)
        evaluate("__reader.extractSurroundingPassage(\(start), \(end))") { result in
            completion(Self.decodeSurroundingPassage(result))
        }
    }

    /// Re-applies a reading position after the web view was temporarily taken
    /// out of the window (in-app browser preview).
    public func restorePosition(_ locator: Locator) {
        if locator.kind == .pdf {
            goToPDFPage(locator.spineIndex, point: pdfDestinationPoint(for: locator))
            return
        }
        pinRestoreOnce(to: locator.start)
        if locator.spineIndex == spineIndex {
            evaluate("__reader.goToPosition(\(json(locator.start)), false)")
        } else {
            loadSpineItem(index: locator.spineIndex, position: locator.start)
        }
    }

    /// Pins resize restore to this position so inspector expansion cannot jump to chapter start.
    public func pinRestore(to position: TextPosition?) {
        if pdfView != nil { return }
        if let position, !position.elementPath.isEmpty {
            pinnedRestorePosition = position
            evaluate("__reader.pinRestore(\(json(position)))")
        } else {
            pinnedRestorePosition = nil
            evaluate("__reader.pinRestore(null)")
        }
    }

    /// Captures the current on-screen position as a one-shot resize anchor so an
    /// imminent width change (opening/closing the sidebar note editor) restores here.
    public func pinRestoreCurrentPositionOnce() {
        if pdfView != nil { return }
        evaluate("__reader.pinRestoreCurrentOnce()")
    }

    /// Captures column geometry before SwiftUI changes the reader's width.
    public func beginWorkspaceRestore(completion: @escaping () -> Void = {}) {
        if pdfView != nil { completion(); return }
        evaluate("__reader.beginWorkspaceRestore()") { [weak self] result in
            if let self, let layout = result as? [String: Any] {
                self.workspaceLayout = layout
                let columns = (layout["columns"] as? NSNumber)?.doubleValue ?? 1
                let width = (layout["columnWidth"] as? NSNumber)?.doubleValue ?? 0
                self.workspaceMinimumWidth = columns * (width + 32)
            }
            completion()
        }
    }

    /// Hands the current spread to the closing resize before widening the view.
    public func endWorkspaceRestore(completion: @escaping () -> Void = {}) {
        if pdfView != nil { completion(); return }
        evaluate("__reader.endWorkspaceRestore()") { [weak self] _ in
            // Match WebKit's command order when open/close requests overlap.
            self?.workspaceLayout = nil
            completion()
        }
    }

    /// Uses a specific text position as the next resize anchor.
    public func pinRestoreOnce(to position: TextPosition) {
        if pdfView != nil { return }
        guard !position.elementPath.isEmpty else { return }
        evaluate("__reader.pinRestoreOnce(\(json(position)))")
    }

    private func pushPinRestore() {
        guard let position = pinnedRestorePosition else { return }
        evaluate("__reader.pinRestore(\(json(position)))")
    }

    private func pushHighlights() {
        let visible = annotations.filter { $0.locator.spineIndex == spineIndex }
        let payloads = visible.map(\.javaScriptPayload)
        guard
            let data = try? JSONSerialization.data(withJSONObject: payloads),
            let json = String(data: data, encoding: .utf8)
        else { return }
        evaluate("__reader.setHighlights(\(json))")
    }

    private func reminderAnchor(_ reminder: ResearchReminder) -> (locator: Locator, quote: String) {
        if let id = reminder.annotationID,
           let annotation = annotations.first(where: { $0.id == id && !$0.isOrphaned }) {
            return (annotation.locator, annotation.text)
        }
        return (reminder.locator, reminder.quotedText)
    }

    private func pushReminders() {
        if pdfView != nil {
            pushPDFReminders()
            return
        }
        guard webView != nil, !isLoading else { return }
        let payloads: [[String: Any]] = reminders.filter { !$0.isCompleted }.compactMap { reminder in
            let anchor = reminderAnchor(reminder)
            guard anchor.locator.kind == .epub, anchor.locator.spineIndex == spineIndex else { return nil }
            var value: [String: Any] = [
                "id": reminder.id.uuidString, "title": reminder.title,
                "text": anchor.quote, "source": reminder.source.rawValue,
                "start": ["elementPath": anchor.locator.start.elementPath, "offset": anchor.locator.start.offset],
            ]
            if let end = anchor.locator.end {
                value["end"] = ["elementPath": end.elementPath, "offset": end.offset]
            }
            return value
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payloads),
              let encoded = String(data: data, encoding: .utf8) else { return }
        evaluate("__reader.setReminders(\(encoded))")
    }

    // MARK: - Settings

    private func applySettings() {
        if pdfView != nil {
            configurePDFLayout()
            return
        }
        applyWebViewChromeColors()
        guard let options = jsonString(settings.runtimeOptions(forWidth: viewportWidth)) else { return }
        evaluate("__reader.configure(\(options), true)")
    }

    /// Paint WKWebView’s under-page / layer with the theme so scroll never flashes white.
    private func applyWebViewChromeColors() {
        #if os(macOS)
        guard let webView else { return }
        let color = settings.theme.nsBackgroundColor
        webView.underPageBackgroundColor = color
        webView.wantsLayer = true
        webView.layer?.backgroundColor = color.cgColor
        #endif
    }

    public func fitPDFPage() {
        guard let pdfView else { return }
        pdfView.autoScales = true
    }

    public func zoomPDFIn() {
        guard let pdfView else { return }
        pdfView.autoScales = false
        pdfView.zoomIn(nil)
    }

    public func zoomPDFOut() {
        guard let pdfView else { return }
        pdfView.autoScales = false
        pdfView.zoomOut(nil)
    }

    // MARK: - PDFKit

    private func installPDFObservers(on view: PDFView) {
        let center = NotificationCenter.default
        pdfObserverTokens = [
            center.addObserver(forName: .PDFViewPageChanged, object: view, queue: .main) { [weak self] _ in
                self?.handlePDFPageChanged()
            },
            center.addObserver(forName: .PDFViewSelectionChanged, object: view, queue: .main) { [weak self] _ in
                self?.handlePDFSelectionChanged()
            },
            center.addObserver(forName: .PDFViewAnnotationHit, object: view, queue: .main) { [weak self] note in
                self?.handlePDFAnnotationHit(note)
            },
            center.addObserver(forName: .PDFViewScaleChanged, object: view, queue: .main) { [weak self] _ in
                self?.pushPDFReminders()
            },
            center.addObserver(forName: .PDFViewVisiblePagesChanged, object: view, queue: .main) { [weak self] _ in
                self?.pushPDFReminders()
            },
        ]
        #if os(macOS)
        view.postsFrameChangedNotifications = true
        pdfObserverTokens.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: .main) { [weak self] _ in
            self?.pushPDFReminders()
        })
        // The PDF's clip view can be recreated when display mode changes.
        // Observe its bounds without retaining an obsolete scroll view.
        pdfObserverTokens.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: nil, queue: .main) { [weak self, weak view] note in
            guard let view, let clip = note.object as? NSClipView, clip.isDescendant(of: view) else { return }
            self?.pushPDFReminders()
        })
        view.documentView?.enclosingScrollView?.contentView.postsBoundsChangedNotifications = true
        #endif
    }

    private func startPDF(at locator: Locator?) {
        guard let pdfBook else { return }
        pageCount = max(1, pdfBook.pageCount)
        goToPDFPage(locator?.spineIndex ?? 0)
        pushPDFHighlights()
        pushPDFReadingMarker()
        pushPDFReminders()
        isLoading = false
    }

    private func configurePDFLayout() {
        guard let view = pdfView else { return }
        let index = currentPDFPageIndex()
        let useSpread = settings.twoPageSpread && viewportWidth >= 1100
        let wanted: PDFDisplayMode = useSpread ? .twoUp : .singlePage
        if view.displayMode != wanted {
            view.displayMode = wanted
            view.displaysAsBook = useSpread
            view.autoScales = true
            goToPDFPage(index, report: false)
        }
        updatePDFVisibleRange()
        pushPDFReminders()
    }

    private func currentPDFPageIndex() -> Int {
        guard let pdfBook, let page = pdfView?.currentPage else { return spineIndex }
        let index = pdfBook.document.index(for: page)
        return index == NSNotFound ? spineIndex : index
    }

    private func pdfDestinationPoint(for locator: Locator) -> CGPoint? {
        guard let pdfBook, let range = locator.pdfRanges?.first,
              range.pageIndex == locator.spineIndex,
              let page = pdfBook.document.page(at: range.pageIndex),
              range.location >= 0, range.location < page.numberOfCharacters
        else { return nil }
        let character = page.characterBounds(at: range.location)
        guard !character.isEmpty else { return nil }
        let crop = page.bounds(for: .cropBox)
        // PDF destinations align this point to the viewport's upper-left.
        // Leave a little room around the anchored text when zoomed in.
        return CGPoint(x: max(crop.minX, character.minX - 36),
                       y: min(crop.maxY, character.maxY + 36))
    }

    private func goToPDFPage(_ requestedIndex: Int, point: CGPoint? = nil, report: Bool = true) {
        guard let pdfBook, let view = pdfView else { return }
        let index = min(max(0, requestedIndex), pdfBook.pageCount - 1)
        guard let target = pdfBook.document.page(at: index) else { return }
        if let point {
            view.go(to: PDFDestination(page: target, at: point))
        } else {
            view.go(to: target)
        }
        if report { handlePDFPageChanged() }
    }

    private func handlePDFPageChanged() {
        guard let pdfBook else { return }
        cancelReadingMarkerPlacement()
        updatePDFVisibleRange()
        let index = visiblePageRange.lowerBound
        spineIndex = index
        page = index
        pageCount = max(1, pdfBook.pageCount)
        chapterTitle = pdfBook.sectionTitle(forPageIndex: index)
        progress = pageCount <= 1 ? 0 : Double(index) / Double(pageCount - 1)
        pushPDFReminders()
        onPositionChanged?(.pdfPage(index, totalProgression: progress))
    }

    private func installPDFReadingMarkerInput() {
        #if os(macOS)
        pdfReadingMarkerMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseUp, .leftMouseDragged, .flagsChanged]
        ) { [weak self] event in
            guard let self else { return event }
            return self.handlePDFReadingMarkerInput(event)
        }
        #endif
    }

    #if os(macOS)
    /// Direct line-start clicks finish on mouse-up so a text drag keeps its usual behavior.
    func handlePDFReadingMarkerInput(_ event: NSEvent) -> NSEvent? {
        if event.type == .leftMouseDown || event.type == .leftMouseDragged || event.type == .flagsChanged {
            cancelPendingPDFMarkerCommit()
        }
        guard hasStarted, !isLoading,
              event.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty,
              let view = pdfView, let window = view.window, event.window === window,
              let content = window.contentView,
              let hit = content.hitTest(content.convert(event.locationInWindow, from: nil)),
              !(hit is ResearchReminderPDFButton),
              hit === view || hit.isDescendant(of: view)
        else {
            pendingPDFLineStartClick = nil
            cancelPendingPDFMarkerCommit()
            return event
        }
        let point = view.convert(event.locationInWindow, from: nil)
        guard view.visibleRect.contains(point) else {
            pendingPDFLineStartClick = nil
            cancelPendingPDFMarkerCommit()
            return event
        }
        switch event.type {
        case .leftMouseDown:
            pendingPDFLineStartClick = nil
            guard event.clickCount == 1 else { return event }
            if isPlacingReadingMarker {
                return placePDFReadingMarker(at: point) ? nil : event
            }
            guard view.currentSelection?.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            else { return event }
            if let locator = pdfLineStartLocator(at: point) {
                pendingPDFLineStartClick = (point, locator)
            }
        case .leftMouseDragged:
            if let pending = pendingPDFLineStartClick,
               hypot(point.x - pending.point.x, point.y - pending.point.y) > 4 {
                pendingPDFLineStartClick = nil
            }
        case .leftMouseUp:
            let pending = pendingPDFLineStartClick
            pendingPDFLineStartClick = nil
            guard let pending, !isPlacingReadingMarker,
                  hypot(point.x - pending.point.x, point.y - pending.point.y) <= 4,
                  view.currentSelection?.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
                  let locator = pdfLineStartLocator(at: point),
                  locator.spineIndex == pending.locator.spineIndex,
                  locator.start == pending.locator.start
            else { return event }
            if let pdfBook, let range = locator.pdfRanges?.first,
               let page = pdfBook.document.page(at: range.pageIndex),
               point.x >= view.convert(page.characterBounds(at: range.location), from: page).minX {
                schedulePDFLineStartMarker(locator)
                return event
            } else {
                placeReadingMarker(locator)
            }
            return nil
        default:
            break
        }
        return event
    }

    private func schedulePDFLineStartMarker(_ locator: Locator) {
        cancelPendingPDFMarkerCommit()
        let generation = pdfMarkerCommitGeneration
        let bookID = pdfBook?.bookID
        let commit = DispatchWorkItem { [weak self] in
            guard let self, self.pdfMarkerCommitGeneration == generation,
                  self.pdfBook?.bookID == bookID, !self.isLoading, !self.isPlacingReadingMarker,
                  self.pdfView?.currentSelection?.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            else { return }
            self.pendingPDFMarkerCommit = nil
            self.placeReadingMarker(locator)
        }
        pendingPDFMarkerCommit = commit
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: commit)
    }
    #endif

    private func cancelPendingPDFMarkerCommit() {
        pendingPDFMarkerCommit?.cancel()
        pendingPDFMarkerCommit = nil
        pdfMarkerCommitGeneration += 1
    }

    /// Only the leading gutter and first glyph are direct marker targets.
    private func pdfLineStartLocator(at point: CGPoint) -> Locator? {
        guard let pdfBook, let view = pdfView,
              let page = view.page(for: point, nearest: false)
        else { return nil }
        let pagePoint = view.convert(point, to: page)
        if pdfLinkContains(pagePoint, on: page) { return nil }
        let pageIndex = pdfBook.document.index(for: page)
        guard pageIndex != NSNotFound, let text = page.string else { return nil }
        let pageText = text as NSString
        let lines = page.selection(for: page.bounds(for: .cropBox))?.selectionsByLine() ?? []
        for line in lines {
            guard line.numberOfTextRanges(on: page) > 0 else { continue }
            let range = line.range(at: 0, on: page)
            guard range.location != NSNotFound, range.location < pageText.length else { continue }
            var offset = range.location
            let end = min(pageText.length, range.location + range.length)
            while offset < end,
                  pageText.substring(with: NSRange(location: offset, length: 1))
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                offset += 1
            }
            guard offset < end else { continue }
            let first = view.convert(page.characterBounds(at: offset), from: page)
            let lineBounds = view.convert(line.bounds(for: page), from: page)
            let target = CGRect(x: first.minX - 22, y: lineBounds.minY - 2,
                                width: first.width + 22, height: lineBounds.height + 4)
            guard target.contains(point) else { continue }
            let progression = pdfBook.pageCount <= 1 ? 0 : Double(pageIndex) / Double(pdfBook.pageCount - 1)
            return .pdfPage(pageIndex, ranges: [PDFTextRange(pageIndex: pageIndex, location: offset, length: 1)],
                            totalProgression: progression,
                            text: pageText.substring(with: NSRange(location: offset, length: end - offset)))
        }
        return nil
    }

    /// Hit-tests actual page text, so clicks in gutters cannot mark another page.
    @discardableResult
    func placePDFReadingMarker(at point: CGPoint) -> Bool {
        guard isPlacingReadingMarker, let pdfBook, let view = pdfView,
              let page = view.page(for: point, nearest: false)
        else { return false }
        let pagePoint = view.convert(point, to: page)
        if pdfLinkContains(pagePoint, on: page) { return false }
        let offset = page.characterIndex(at: pagePoint)
        guard offset != NSNotFound, offset >= 0, offset < page.numberOfCharacters else { return false }
        let bounds = page.characterBounds(at: offset)
        guard !bounds.isEmpty, bounds.insetBy(dx: -4, dy: -3).contains(pagePoint) else { return false }
        let pageIndex = pdfBook.document.index(for: page)
        guard pageIndex != NSNotFound else { return false }
        let range = PDFTextRange(pageIndex: pageIndex, location: offset, length: 1)
        let progression = pdfBook.pageCount <= 1 ? 0 : Double(pageIndex) / Double(pdfBook.pageCount - 1)
        placeReadingMarker(.pdfPage(pageIndex, ranges: [range], totalProgression: progression,
                                   text: page.selection(for: NSRange(location: offset, length: 1))?.string))
        return true
    }

    private func pdfLinkContains(_ point: CGPoint, on page: PDFPage) -> Bool {
        page.annotations.contains { annotation in
            // PDFAnnotation.type is the bare subtype name; other PDFKit subtype
            // representations may include the PDF name's leading slash. Check
            // every link because another annotation can be painted on top of it.
            annotation.type?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "Link"
                && annotation.bounds.contains(point)
        }
    }

    private func pushPDFReadingMarker() {
        if let existing = pdfReadingMarkerAnnotation { existing.page?.removeAnnotation(existing) }
        pdfReadingMarkerAnnotation = nil
        guard let pdfBook, let marker = readingMarker, marker.kind == .pdf,
              let page = pdfBook.document.page(at: marker.spineIndex),
              let range = marker.pdfRanges?.first,
              range.pageIndex == marker.spineIndex, range.location >= 0,
              range.location < page.numberOfCharacters
        else { return }
        let character = page.characterBounds(at: range.location)
        guard !character.isEmpty else { return }
        let line = page.selectionForLine(at: CGPoint(x: character.midX, y: character.midY))?.bounds(for: page) ?? character
        let crop = page.bounds(for: .cropBox)
        let markerBounds = CGRect(x: max(crop.minX + 3, line.minX - 22), y: character.midY - 7,
                                  width: 13, height: 14)
        let annotation = ReadingMarkerPDFAnnotation(bounds: markerBounds, forType: .stamp, withProperties: nil)
        annotation.userName = "kodi-reading-marker"
        annotation.contents = "Stopped reading here"
        annotation.shouldPrint = false
        page.addAnnotation(annotation)
        pdfReadingMarkerAnnotation = annotation
    }

    private func pushPDFReminders() {
        #if os(macOS)
        isReminderBadgeFocused = false
        pdfReminderButtons.values.forEach { $0.removeFromSuperview() }
        pdfReminderButtons.removeAll()
        guard let pdfBook, let view = pdfView, !view.bounds.isEmpty else { return }
        let visible = Set(view.visiblePages.map { pdfBook.document.index(for: $0) })
        var occupied: [CGRect] = []
        let open = reminders.filter { !$0.isCompleted }.sorted {
            $0.createdAt == $1.createdAt ? $0.id.uuidString < $1.id.uuidString : $0.createdAt < $1.createdAt
        }
        for reminder in open {
            let anchor = reminderAnchor(reminder)
            guard anchor.locator.kind == .pdf else { continue }
            let locator: Locator
            if reminder.source == .page, anchor.locator.pdfRanges?.isEmpty != false {
                locator = anchor.locator
            } else {
                guard let resolved = resolvePDFLocator(anchor.locator, quote: anchor.quote).locator else { continue }
                locator = resolved
            }
            let last = locator.pdfRanges?.last
            let index = last?.pageIndex ?? locator.spineIndex
            guard visible.contains(index), let page = pdfBook.document.page(at: index) else { continue }
            let pageRect = view.convert(page.bounds(for: view.displayBox), from: page)
            guard pageRect.width >= 28, pageRect.height >= 28 else { continue }
            let size: CGFloat = 22
            var frame: CGRect
            if let last,
               let selection = page.selection(for: NSRange(location: last.location, length: last.length)),
               let line = selection.selectionsByLine().last {
                let rect = view.convert(line.bounds(for: page), from: page)
                guard !rect.isEmpty else { continue }
                frame = CGRect(x: rect.maxX + 6, y: rect.midY - size / 2, width: size, height: size)
            } else if reminder.source == .page {
                frame = CGRect(x: pageRect.maxX - size - 12,
                               y: view.isFlipped ? pageRect.minY + 12 : pageRect.maxY - size - 12,
                               width: size, height: size)
            } else { continue }
            frame.origin.x = min(max(pageRect.minX + 3, frame.minX), pageRect.maxX - size - 3)
            frame.origin.y = min(max(pageRect.minY + 3, frame.minY), pageRect.maxY - size - 3)
            for _ in 0..<open.count where occupied.contains(where: { $0.insetBy(dx: -2, dy: -2).intersects(frame) }) {
                frame.origin.y += view.isFlipped ? size + 4 : -(size + 4)
            }
            guard pageRect.contains(frame), view.visibleRect.intersects(frame) else { continue }
            let button = ResearchReminderPDFButton(reminder: reminder)
            button.frame = frame
            button.onPress = { [weak self, weak view, weak button] in
                guard let self, let view, let button,
                      self.reminders.contains(where: { $0.id == reminder.id && !$0.isCompleted }) else { return }
                self.onReminderActivated?(reminder.id, self.pdfOverlayRect(button.frame, in: view))
            }
            button.onFocusChange = { [weak self] in self?.isReminderBadgeFocused = $0 }
            view.addSubview(button)
            pdfReminderButtons[reminder.id] = button
            occupied.append(frame)
        }
        #endif
    }

    private func updatePDFVisibleRange() {
        guard let pdfBook, let view = pdfView else { return }
        let visible = view.visiblePages.compactMap { page -> Int? in
            let index = pdfBook.document.index(for: page)
            return index == NSNotFound ? nil : index
        }
        let lower = visible.min() ?? currentPDFPageIndex()
        let upper = visible.max() ?? lower
        visiblePageRange = lower...upper
    }

    private func goToAdjacentPDFOutline(forward: Bool) {
        guard let pdfBook else { return }
        let pages = pdfBook.outline.flatMap(\.flattened).compactMap { entry -> Int? in
            guard case .pdf(let page, _, _) = entry.destination else { return nil }
            return page
        }
        let unique = Array(Set(pages)).sorted()
        let target = forward
            ? unique.first(where: { $0 > spineIndex })
            : unique.last(where: { $0 < spineIndex })
        if let target { goToPDFPage(target) }
    }

    private func handlePDFSelectionChanged() {
        guard let pdfBook, let view = pdfView, pdfBook.allowsTextExtraction,
              let pdfSelection = view.currentSelection,
              let text = pdfSelection.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty
        else {
            selection = nil
            return
        }

        cancelPendingPDFMarkerCommit()

        var ranges: [PDFTextRange] = []
        var viewRect = CGRect.null
        for selectedPage in pdfSelection.pages {
            let pageIndex = pdfBook.document.index(for: selectedPage)
            guard pageIndex != NSNotFound else { continue }
            for index in 0..<pdfSelection.numberOfTextRanges(on: selectedPage) {
                let range = pdfSelection.range(at: index, on: selectedPage)
                guard range.location != NSNotFound, range.length > 0 else { continue }
                ranges.append(PDFTextRange(pageIndex: pageIndex, location: range.location, length: range.length))
            }
            viewRect = viewRect.union(pdfOverlayRect(
                view.convert(pdfSelection.bounds(for: selectedPage), from: selectedPage),
                in: view
            ))
        }
        guard let first = ranges.first else { selection = nil; return }
        selection = ReaderSelection(
            text: text,
            locator: .pdfPage(first.pageIndex, ranges: ranges, text: text),
            rect: viewRect.isNull ? .zero : viewRect
        )
    }

    private func pushPDFHighlights() {
        guard let pdfBook else { return }
        for existing in pdfHighlightAnnotations.values.flatMap({ $0 }) {
            existing.page?.removeAnnotation(existing)
        }
        pdfHighlightAnnotations.removeAll()

        var resolutions: [AnchorResolution] = []
        for annotation in annotations where annotation.locator.kind == .pdf {
            let result = resolvePDFLocator(annotation.locator, quote: annotation.text)
            guard let locator = result.locator else {
                resolutions.append(AnchorResolution(id: annotation.id, status: .orphaned))
                continue
            }
            var rendered: [PDFAnnotation] = []
            for storedRange in locator.pdfRanges ?? [] {
                guard let page = pdfBook.document.page(at: storedRange.pageIndex),
                      let selected = page.selection(for: NSRange(location: storedRange.location, length: storedRange.length))
                else { continue }
                for line in selected.selectionsByLine() {
                    let bounds = line.bounds(for: page)
                    guard !bounds.isEmpty else { continue }
                    let subtype: PDFAnnotationSubtype = annotation.visibleHighlightColor == .underline
                        ? .underline
                        : .highlight
                    let highlight = PDFAnnotation(bounds: bounds, forType: subtype, withProperties: nil)
                    highlight.color = annotation.visibleHighlightColor.nsColor
                    highlight.userName = "kodi:\(annotation.id.uuidString)"
                    page.addAnnotation(highlight)
                    rendered.append(highlight)
                }
            }
            pdfHighlightAnnotations[annotation.id] = rendered
            let status: AnchorStatus = result.repaired ? .repaired : .resolved
            resolutions.append(AnchorResolution(id: annotation.id, status: status, locator: result.repaired ? locator : nil))
        }
        if !resolutions.isEmpty {
            for resolution in resolutions {
                guard let index = annotations.firstIndex(where: { $0.id == resolution.id }) else { continue }
                annotations[index].anchorStatus = resolution.status
                if let locator = resolution.locator { annotations[index].locator = locator }
            }
            onAnchorsResolved?(resolutions)
        }
    }

    private func resolvePDFLocator(_ locator: Locator, quote: String) -> (locator: Locator?, repaired: Bool) {
        guard let pdfBook, let ranges = locator.pdfRanges, !ranges.isEmpty else { return (nil, false) }
        let extracted = ranges.compactMap { item -> String? in
            guard let page = pdfBook.document.page(at: item.pageIndex) else { return nil }
            return page.selection(for: NSRange(location: item.location, length: item.length))?.string
        }.joined(separator: "\n")
        if normalizedPDFText(extracted) == normalizedPDFText(quote) { return (locator, false) }

        guard let page = pdfBook.document.page(at: locator.spineIndex),
              let pageText = page.string,
              let found = pageText.range(of: quote, options: [.caseInsensitive, .diacriticInsensitive])
        else { return (nil, false) }
        let nsRange = NSRange(found, in: pageText)
        return (.pdfPage(locator.spineIndex, ranges: [PDFTextRange(
            pageIndex: locator.spineIndex,
            location: nsRange.location,
            length: nsRange.length
        )], totalProgression: locator.totalProgression, text: quote), true)
    }

    private func normalizedPDFText(_ value: String) -> String {
        value.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func handlePDFAnnotationHit(_ notification: Notification) {
        let hit = notification.userInfo?["PDFAnnotationHit"] as? PDFAnnotation
        guard let marker = hit?.userName, marker.hasPrefix("kodi:"),
              let id = UUID(uuidString: String(marker.dropFirst(5))),
              let view = pdfView, let page = hit?.page
        else { return }
        let rect = pdfOverlayRect(view.convert(hit?.bounds ?? .zero, from: page), in: view)
        onHighlightActivated?(id, rect)
    }

    fileprivate func handlePDFLink(_ url: URL) {
        if let onExternalLink {
            onExternalLink(url)
        } else {
            #if os(macOS)
            NSWorkspace.shared.open(url)
            #endif
        }
    }

    private func pdfOverlayRect(_ rect: CGRect, in view: PDFView) -> CGRect {
        guard !view.isFlipped else { return rect }
        return CGRect(
            x: rect.minX,
            y: view.bounds.height - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    private func pdfSurroundingPassage(for locator: Locator) -> ReaderSurroundingPassage {
        guard let pdfBook, let first = locator.pdfRanges?.first,
              let page = pdfBook.document.page(at: first.pageIndex), let pageText = page.string
        else { return ReaderSurroundingPassage(quote: locator.text ?? "") }
        let start = min(max(0, first.location), pageText.utf16.count)
        let end = min(pageText.utf16.count, start + max(0, first.length))
        let beforeStart = max(0, start - 1200)
        let afterEnd = min(pageText.utf16.count, end + 1200)
        let ns = pageText as NSString
        return ReaderSurroundingPassage(
            before: ns.substring(with: NSRange(location: beforeStart, length: start - beforeStart)),
            quote: locator.text ?? ns.substring(with: NSRange(location: start, length: end - start)),
            after: ns.substring(with: NSRange(location: end, length: afterEnd - end))
        )
    }

    // MARK: - Message handling

    fileprivate func navigationFinished(_ navigation: WKNavigation) {
        guard isLoading, navigation === chapterNavigation else { return }
        evaluate("typeof window.__reader?.start === 'function'") { [weak self] result in
            guard let self, self.isLoading, navigation === self.chapterNavigation else { return }
            if result as? Bool == false {
                self.reportLoadFailure("The reader couldn’t start in this chapter.")
            }
        }
    }

    fileprivate func navigationFailed(_ navigation: WKNavigation?, error: Error) {
        guard navigation === chapterNavigation else { return }
        reportLoadFailure(error.localizedDescription)
    }

    fileprivate func reportLoadFailure(_ message: String) {
        chapterTimeout?.cancel()
        chapterTimeout = nil
        chapterLoadFailed = true
        switch referenceNavigation {
        case .following(let point), .rollback(let point): rememberReferenceOrigin(point)
        default: break
        }
        endReferenceNavigation()
        isLoading = false
        errorMessage = message
    }

    fileprivate func handle(message body: [String: Any]) {
        if let sourceID = body["documentID"] as? String, sourceID != documentID { return }
        guard let type = body["type"] as? String else { return }

        switch type {
        case "domReady":
            if isLoading { startRuntime() }
        case "ready":
            if isLoading { handleReady(body) }
        case "pageChanged":
            handlePageChanged(body)
        case "selection":
            handleSelection(body)
        case "selectionCleared":
            selection = nil
        case "readingMarkerPlaced":
            handleReadingMarkerPlaced(body)
        case "highlightTapped":
            handleHighlightTapped(body)
        case "reminderTapped":
            handleReminderTapped(body)
        case "reminderFocusChanged":
            if book != nil, webView != nil, !isLoading {
                isReminderBadgeFocused = body["focused"] as? Bool ?? false
            }
        case "highlightsResolved":
            handleHighlightsResolved(body)
        case "link":
            handleLink(body)
        case "reachedEnd":
            goToNextChapter()
        case "reachedStart":
            goToPreviousChapter()
        case "error":
            let context = body["context"] as? String ?? "reader"
            let message = body["message"] as? String ?? "unknown error"
            if isLoading && context == "start" { reportLoadFailure(message) }
            else { errorMessage = "\(context): \(message)" }
        default:
            break
        }
    }

    private func startRuntime() {
        var options = settings.runtimeOptions(forWidth: viewportWidth)
        options["spineIndex"] = spineIndex
        options["documentID"] = documentID
        #if os(macOS)
        options["markerClickDelay"] = NSEvent.doubleClickInterval * 1000
        #endif
        if let workspaceLayout { options["workspaceLayout"] = workspaceLayout }
        guard let encoded = jsonString(options) else { return }
        evaluate("__reader.start(\(encoded))")
    }

    private func handleReady(_ body: [String: Any]) {
        chapterTimeout?.cancel()
        chapterTimeout = nil
        pageCount = body["pageCount"] as? Int ?? 1

        if pendingGoToEnd {
            evaluate("__reader.goToEnd()")
        } else if let fragment = pendingFragment {
            positionAtReferenceFragment(fragment)
        } else if let position = pendingPosition, !position.elementPath.isEmpty {
            if referenceNavigation != nil { restoreReferencePosition(position) }
            else { evaluate("__reader.goToPosition(\(json(position)), false)") }
        } else if case .following(let point) = referenceNavigation {
            rememberReferenceOrigin(point)
            endReferenceNavigation()
        } else if let position = pendingPosition, referenceNavigation != nil {
            restoreReferencePosition(position)
        }

        pendingGoToEnd = false
        pendingFragment = nil
        pendingPosition = nil

        pushHighlights()
        pushReadingMarker()
        pushNarrationRange()
        pushPinRestore()
        // Evaluations run in order, so this reports the position after any
        // restore above has been applied. Without it, opening a book at its
        // first page would never emit a position or update progress.
        evaluate("__reader.notifyState()")
        isLoading = false
        pushReminders()
    }

    private func handlePageChanged(_ body: [String: Any]) {
        // Column paging leaves the DOM selection intact; dismiss the palette.
        if selection != nil {
            clearSelection()
        }

        page = body["page"] as? Int ?? 0
        pageCount = max(1, body["pageCount"] as? Int ?? 1)

        let withinChapter = body["progression"] as? Double ?? 0
        progress = overallProgress(spineIndex: spineIndex, withinChapter: withinChapter)

        guard
            let raw = body["position"] as? [String: Any],
            let position = decodePosition(raw)
        else { return }

        onPositionChanged?(
            Locator(spineIndex: spineIndex, start: position, totalProgression: progress)
        )
    }

    private func handleSelection(_ body: [String: Any]) {
        guard
            let text = body["text"] as? String,
            let locatorBody = body["locator"] as? [String: Any],
            let startRaw = locatorBody["start"] as? [String: Any],
            let start = decodePosition(startRaw)
        else { return }

        let end = (locatorBody["end"] as? [String: Any]).flatMap(decodePosition)
        let rect = decodeRect(body["rect"] as? [String: Any])

        selection = ReaderSelection(
            text: text,
            locator: Locator(spineIndex: spineIndex, start: start, end: end, text: text),
            rect: rect
        )
    }

    private func handleReadingMarkerPlaced(_ body: [String: Any]) {
        guard isPlacingReadingMarker || body["lineStart"] as? Bool == true, !isLoading,
              body["spineIndex"] as? Int == spineIndex,
              let raw = body["position"] as? [String: Any],
              let position = decodePosition(raw), !position.elementPath.isEmpty
        else { return }
        placeReadingMarker(Locator(spineIndex: spineIndex, start: position,
                                   totalProgression: progress, text: body["text"] as? String))
    }

    private func handleHighlightTapped(_ body: [String: Any]) {
        guard
            let idString = body["id"] as? String,
            let id = UUID(uuidString: idString)
        else { return }
        onHighlightActivated?(id, decodeRect(body["rect"] as? [String: Any]))
    }

    private func handleReminderTapped(_ body: [String: Any]) {
        guard let raw = body["id"] as? String, let id = UUID(uuidString: raw),
              reminders.contains(where: { $0.id == id && !$0.isCompleted }) else { return }
        onReminderActivated?(id, decodeRect(body["rect"] as? [String: Any]))
    }

    private func handleHighlightsResolved(_ body: [String: Any]) {
        guard let rawResults = body["results"] as? [[String: Any]] else { return }

        let resolutions: [AnchorResolution] = rawResults.compactMap { raw in
            guard
                let idString = raw["id"] as? String,
                let id = UUID(uuidString: idString),
                let statusRaw = raw["status"] as? String,
                let status = AnchorStatus(rawValue: statusRaw)
            else { return nil }

            var repaired: Locator?
            if status == .repaired, let locatorBody = raw["locator"] as? [String: Any] {
                guard
                    let startRaw = locatorBody["start"] as? [String: Any],
                    let start = decodePosition(startRaw)
                else { return AnchorResolution(id: id, status: status) }
                let end = (locatorBody["end"] as? [String: Any]).flatMap(decodePosition)
                repaired = Locator(spineIndex: spineIndex, start: start, end: end)
            }
            return AnchorResolution(id: id, status: status, locator: repaired)
        }

        // Keep the in-memory annotation list in sync so later paints use the
        // repaired locators without waiting for a store round-trip.
        if !resolutions.isEmpty {
            for resolution in resolutions {
                guard let index = annotations.firstIndex(where: { $0.id == resolution.id }) else {
                    continue
                }
                annotations[index].anchorStatus = resolution.status
                if let locator = resolution.locator {
                    annotations[index].locator = locator
                }
            }
            onAnchorsResolved?(resolutions)
            pushReminders()
        }
    }

    private func handleLink(_ body: [String: Any]) {
        guard let href = body["href"] as? String, let book else { return }

        // Web links go in-app when the host wired a handler; mailto/tel stay
        // with the system default. Everything else is treated as in-book.
        if let url = URL(string: href), let scheme = url.scheme?.lowercased() {
            if scheme == "http" || scheme == "https" {
                if let onExternalLink {
                    onExternalLink(url)
                } else {
                    #if os(macOS)
                    NSWorkspace.shared.open(url)
                    #endif
                }
                return
            }
            if scheme == "mailto" || scheme == "tel" {
                #if os(macOS)
                NSWorkspace.shared.open(url)
                #endif
                return
            }
        }

        let order = book.publication.readingOrder
        guard !isLoading, !isReferenceNavigationInProgress, order.indices.contains(spineIndex),
              body["documentID"] as? String == documentID,
              body["spineIndex"] as? Int == spineIndex,
              let rawPosition = body["position"] as? [String: Any],
              let position = decodePosition(rawPosition) else { return }

        let (rawPath, rawFragment) = EPUBPath.splitFragment(href)
        let fragment = rawFragment.map { $0.removingPercentEncoding ?? $0 }
        let resolved = rawPath.isEmpty ? order[spineIndex].path : EPUBPath.resolve(href: rawPath, relativeTo: order[spineIndex].path)
        guard let index = book.publication.spineIndex(forPath: resolved) else { return }
        let origin = ReferenceReturnPoint(locator: Locator(spineIndex: spineIndex, start: position), chapterTitle: chapterTitle)
        beginReferenceNavigation(.following(origin))
        if index == spineIndex {
            let operationID = referenceNavigationID
            evaluate("__reader.referenceDestination(\(jsString(fragment ?? "")))") { [weak self] result in
                guard let self, self.referenceNavigationID == operationID else { return }
                guard let destination = result as? [String: Any], destination["moves"] as? Bool == true else {
                    self.endReferenceNavigation()
                    return
                }
                self.onReferenceNavigationWillBegin?()
                self.positionAtReferenceFragment(fragment ?? "")
            }
        } else {
            onReferenceNavigationWillBegin?()
            loadSpineItem(index: index, fragment: fragment)
        }
    }

    private func positionAtReferenceFragment(_ fragment: String) {
        let operationID = referenceNavigationID
        evaluate("__reader.goToFragment(\(jsString(fragment)), false)") { [weak self] result in
            guard let self, self.referenceNavigationID == operationID,
                  case .following(let origin) = self.referenceNavigation else { return }
            if result as? Bool == true {
                self.rememberReferenceOrigin(origin)
                self.endReferenceNavigation()
            } else if origin.locator.spineIndex != self.spineIndex {
                self.referenceNavigation = .rollback(origin)
                self.loadSpineItem(index: origin.locator.spineIndex, position: origin.locator.start)
            } else {
                self.endReferenceNavigation()
            }
        }
    }

    // MARK: - Progress weighting

    /// Chapters are weighted by uncompressed byte size, so the progress bar
    /// tracks how much reading is left rather than how many files are left.
    private func computeSpineWeights(for book: EPUBBook) {
        let order = book.publication.readingOrder
        let sizes = order.map { max(1, Double(book.container.uncompressedSize(at: $0.path))) }
        let total = sizes.reduce(0, +)

        guard total > 0 else {
            let uniform = 1.0 / Double(max(1, order.count))
            spineWeights = Array(repeating: uniform, count: order.count)
            spineOffsets = (0..<order.count).map { Double($0) * uniform }
            return
        }

        spineWeights = sizes.map { $0 / total }
        var running = 0.0
        spineOffsets = spineWeights.map { weight in
            defer { running += weight }
            return running
        }
    }

    private func overallProgress(spineIndex: Int, withinChapter: Double) -> Double {
        guard spineOffsets.indices.contains(spineIndex) else { return 0 }
        let start = spineOffsets[spineIndex]
        let weight = spineWeights[spineIndex]
        return min(1, max(0, start + weight * min(max(withinChapter, 0), 1)))
    }

    // MARK: - Bridging helpers

    /// Runs a script against the current document.
    ///
    /// Failures are swallowed: a chapter can finish loading between the call
    /// and its evaluation, which invalidates the script through no fault of
    /// the caller, and the reader recovers on the next document's `ready`.
    private func evaluate(_ script: String, completion: ((Any?) -> Void)? = nil) {
        guard let webView else {
            completion?(nil)
            return
        }
        webView.evaluateJavaScript(script) { result, _ in
            completion?(result)
        }
    }

    #if DEBUG
    /// Test hook for inspecting the live document.
    func evaluateForTesting(_ script: String, completion: @escaping (Any?) -> Void) {
        evaluate(script, completion: completion)
    }
    #endif

    private func decodePosition(_ raw: [String: Any]) -> TextPosition? {
        guard let path = raw["elementPath"] as? [Int] else { return nil }
        return TextPosition(elementPath: path, offset: raw["offset"] as? Int ?? 0)
    }

    private static func decodeSurroundingPassage(_ result: Any?) -> ReaderSurroundingPassage {
        let body: [String: Any]
        if let string = result as? String,
           let data = string.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            body = parsed
        } else if let parsed = result as? [String: Any] {
            body = parsed
        } else {
            return ReaderSurroundingPassage()
        }
        return ReaderSurroundingPassage(
            before: (body["before"] as? String) ?? "",
            quote: (body["quote"] as? String) ?? "",
            after: (body["after"] as? String) ?? ""
        )
    }

    private static func intPath(_ raw: Any?) -> [Int]? {
        guard let array = raw as? [Any] else { return raw as? [Int] }
        return array.map(intValue)
    }

    private static func intValue(_ raw: Any?) -> Int {
        if let number = raw as? NSNumber { return number.intValue }
        if let value = raw as? Int { return value }
        return 0
    }

    private func decodeRect(_ raw: [String: Any]?) -> CGRect {
        guard let raw else { return .zero }
        return CGRect(
            x: raw["x"] as? Double ?? 0,
            y: raw["y"] as? Double ?? 0,
            width: raw["width"] as? Double ?? 0,
            height: raw["height"] as? Double ?? 0
        )
    }

    private func json(_ position: TextPosition) -> String {
        let object: [String: Any] = [
            "elementPath": position.elementPath,
            "offset": position.offset,
        ]
        return jsonString(object) ?? "{}"
    }

    private func jsonString(_ object: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func jsString(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "\"\(escaped)\""
    }
}

// MARK: - Delegate proxies

/// Holds the controller weakly, because `WKUserContentController` retains its
/// message handlers and would otherwise keep the controller alive forever.
private final class MessageProxy: NSObject, WKScriptMessageHandler {
    weak var controller: ReaderController?

    init(controller: ReaderController) {
        self.controller = controller
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let body = message.body as? [String: Any] else { return }
        controller?.handle(message: body)
    }
}

private final class NavigationProxy: NSObject, WKNavigationDelegate {
    weak var controller: ReaderController?

    init(controller: ReaderController) {
        self.controller = controller
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        // Only our own scheme may load; reader.js intercepts real links and
        // reports them so the controller can decide what to do.
        guard let url = navigationAction.request.url else {
            return decisionHandler(.cancel)
        }
        decisionHandler(url.scheme == EPUBSchemeHandler.scheme ? .allow : .cancel)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        controller?.navigationFailed(navigation, error: error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        controller?.navigationFailed(navigation, error: error)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let navigation { controller?.navigationFinished(navigation) }
    }

    /// Almost always a missing sandbox entitlement or a memory kill. Without
    /// surfacing it the window just stays blank with no clue why.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        controller?.reportLoadFailure("The rendering process stopped unexpectedly.")
    }
}

private final class PDFLinkProxy: NSObject, PDFViewDelegate {
    weak var controller: ReaderController?

    init(controller: ReaderController) {
        self.controller = controller
    }

    func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
        controller?.handlePDFLink(url)
    }
}

/// A transient page annotation scales with the text as PDFKit zooms and pages.
private final class ReadingMarkerPDFAnnotation: PDFAnnotation {
    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        context.saveGState()
        context.setFillColor(CGColor(red: 0.24, green: 0.52, blue: 0.39, alpha: 0.95))
        context.move(to: CGPoint(x: bounds.minX, y: bounds.minY))
        context.addLine(to: CGPoint(x: bounds.maxX - 4, y: bounds.minY))
        context.addLine(to: CGPoint(x: bounds.maxX, y: bounds.midY))
        context.addLine(to: CGPoint(x: bounds.maxX - 4, y: bounds.maxY))
        context.addLine(to: CGPoint(x: bounds.minX, y: bounds.maxY))
        context.closePath()
        context.fillPath()
        context.restoreGState()
    }
}

#if os(macOS)
/// Accessible controls stay outside the PDF document and never enter exports.
private final class ResearchReminderPDFButton: NSButton {
    var onPress: (() -> Void)?
    var onFocusChange: ((Bool) -> Void)?

    init(reminder: ResearchReminder) {
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier(ReaderKeyTarget.researchReminderIdentifierPrefix + reminder.id.uuidString)
        image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyDown
        isBordered = false
        contentTintColor = .secondaryLabelColor
        toolTip = reminder.title
        setAccessibilityLabel("Research reminder: " + reminder.title)
        target = self
        action = #selector(activate)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocusChange?(true) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { onFocusChange?(false) }
        return accepted
    }

    @objc private func activate() { onPress?() }
}

private extension HighlightColor {
    var nsColor: NSColor {
        switch self {
        case .yellow: return NSColor(calibratedRed: 1, green: 0.80, blue: 0.18, alpha: 0.48)
        case .green: return NSColor(calibratedRed: 0.42, green: 0.82, blue: 0.30, alpha: 0.44)
        case .blue: return NSColor(calibratedRed: 0.24, green: 0.62, blue: 0.96, alpha: 0.44)
        case .pink: return NSColor(calibratedRed: 1, green: 0.42, blue: 0.64, alpha: 0.44)
        case .purple: return NSColor(calibratedRed: 0.67, green: 0.43, blue: 0.94, alpha: 0.44)
        case .underline: return NSColor(calibratedRed: 0.90, green: 0.55, blue: 0.05, alpha: 0.85)
        }
    }
}
#endif
