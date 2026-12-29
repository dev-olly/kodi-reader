import EpubKit
import WebKit
import XCTest
import ZIPFoundation
@testable import ReaderUI

final class NarrationTests: XCTestCase {
    @MainActor
    func testXHTMLSpineItemWithXMLFilenamePaginatesAndNarrates() async throws {
        let (reader, view) = try open(chapter: 1, filename: "content-0012.xml")
        defer { reader.tearDown() }
        try await waitForLoad(reader)
        XCTAssertNil(reader.errorMessage)
        XCTAssertGreaterThan(reader.pageCount, 1)
        let type = try await view.evaluateJavaScript("document.contentType")
        XCTAssertEqual(type as? String, "application/xhtml+xml")
        let visible = await reader.narrationChapter(fromChapterStart: true)
        XCTAssertEqual(visible?.passages.first?.text, "Opening")
        let book = try XCTUnwrap(reader.book)
        let background = try await ReaderController.narrationChapter(in: book, chapter: 1)
        XCTAssertEqual(visible, background)
    }

    @MainActor
    func testMissingRuntimeEndsLoadingAndAllowsAnotherChapterToOpen() async throws {
        let (reader, _) = try open(chapter: 1, blockScript: true)
        defer { reader.tearDown() }
        try await waitForLoad(reader)
        XCTAssertTrue(reader.chapterLoadFailed)
        XCTAssertNotNil(reader.errorMessage)
        let unavailable = await reader.narrationChapter()
        XCTAssertNil(unavailable)
        reader.retryChapter()
        XCTAssertTrue(reader.isLoading)
        reader.go(to: .startOfBook())
        try await waitForLoad(reader)
        XCTAssertEqual(reader.spineIndex, 0)
        XCTAssertFalse(reader.chapterLoadFailed)
        XCTAssertNil(reader.errorMessage)
    }

    @MainActor
    private func waitForLoad(_ reader: ReaderController) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while reader.isLoading && .now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(reader.isLoading, "Reader is still loading after WebKit displayed the chapter")
        if reader.isLoading { throw URLError(.timedOut) }
    }

    @MainActor
    func testListeningFromSelectionAndReopeningKeepTheWholeTimeline() async throws {
        let (reader, _) = try open(chapter: 1)
        defer { reader.tearDown() }
        let loaded = await reader.narrationChapter(fromChapterStart: true)
        let chapter = try XCTUnwrap(loaded)
        XCTAssertEqual(chapter.language, "en-GB")
        XCTAssertEqual(chapter.index, 0)
        XCTAssertEqual(chapter.passages.prefix(4).map(\.text), [
            "Opening", "An English book.", "Read 3,000 pages.", "A 10 m2 room."
        ])
        XCTAssertFalse(chapter.passages.contains { $0.text.contains("Ignore") })
        let long = chapter.passages.filter { $0.text.hasPrefix("word") }
        XCTAssertEqual(long.map(\.text).joined(separator: " "), Self.longSentence)
        XCTAssertTrue(chapter.passages.allSatisfy { $0.text.utf16.count <= 350 })

        // Start halfway through a sentence. The selection ends before the
        // punctuation, but Listen from Here keeps the rest of the chapter.
        var anchor = chapter.passages[1].locator
        anchor.start.offset += 3
        anchor.end?.offset -= 1
        let selection = ReaderSelection(text: "English book", locator: anchor, rect: .zero)
        let bounded = await reader.narrationPassages(selection: selection)
        XCTAssertEqual(bounded?.map(\.text), ["English book"])
        XCTAssertEqual(bounded?.first?.offset, 10)
        XCTAssertEqual(bounded?.first?.endOffset, 22)
        let result = await reader.narrationChapter(from: anchor)
        let fromHere = try XCTUnwrap(result)
        XCTAssertEqual(fromHere.index, 2)
        XCTAssertEqual(fromHere.passages.map(\.text).prefix(4), ["Opening", "An", "English book.", "Read 3,000 pages."])
        let saved = fromHere.passages[fromHere.index].locator
        let book = try XCTUnwrap(reader.book)
        let restored = try await ReaderController.narrationChapter(in: book, chapter: 1, from: saved)
        XCTAssertEqual(fromHere, restored)

        anchor.spineIndex = 0
        let wrongChapter = await reader.narrationChapter(from: anchor)
        XCTAssertNil(wrongChapter)
    }

    @MainActor
    func testCrossDeviceOffsetsAndFractionAcrossPassageBoundaries() async throws {
        let (reader, _) = try open(chapter: 1)
        defer { reader.tearDown() }
        let loaded = await reader.narrationChapter(fromChapterStart: true)
        let chapter = try XCTUnwrap(loaded)
        // Mobile counts reference markers before removing them from speech.
        // br and whitespace runs add a single space. Soft hyphens add none.
        XCTAssertEqual(chapter.passages[1].offset, 7)
        XCTAssertEqual(chapter.passages[1].endOffset, 23)
        XCTAssertEqual(chapter.passages[2].offset, 30)
        XCTAssertEqual(chapter.passages[4].text, "Café 🌿 cooperate next.")
        let normalized = "OpeningAn English book.Ignore Read 3,000 pages.A 10 m2 room.42Café 🌿 cooperate[3] next."
        XCTAssertEqual(chapter.passages[4].endOffset, normalized.utf16.count)
        XCTAssertEqual(chapter.passages[5].offset, normalized.utf16.count)

        let point = try XCTUnwrap(chapter.cursor(at: 1, fraction: 0.5))
        XCTAssertNil(point.start)
        XCTAssertEqual(chapter.target(for: point)?.fraction, 0.5)
        var locator = chapter.passages[1].locator
        locator.start.offset += 3
        let splitResult = await reader.narrationChapter(from: locator)
        let split = try XCTUnwrap(splitResult)
        let remapped = try XCTUnwrap(split.target(for: point))
        XCTAssertEqual(remapped.index, 2)
        XCTAssertEqual(remapped.fraction, 5.0 / 13, accuracy: 0.000001)
        let back = try XCTUnwrap(split.cursor(at: remapped.index, fraction: remapped.fraction))
        XCTAssertEqual(chapter.target(for: back)?.fraction, 0.5)
        let gap = ListeningCursor(spineIndex: 1, index: 4, offset: 26)
        XCTAssertEqual(chapter.target(for: gap)?.index, 2)
        XCTAssertEqual(chapter.target(for: gap)?.fraction, 0)
        let legacy = ListeningCursor(spineIndex: 1, index: 999, start: locator.start)
        XCTAssertEqual(split.target(for: legacy)?.index, 2)
        XCTAssertNil(chapter.target(for: ListeningCursor(spineIndex: 0, index: 1)))
        XCTAssertNil(chapter.target(for: ListeningCursor(spineIndex: 1, index: 1, fraction: .nan)))
    }

    @MainActor
    func testWordCuePreservesSelectionAndOtherHighlights() async throws {
        let (reader, view) = try open(chapter: 1)
        defer { reader.tearDown() }
        let loaded = await reader.narrationChapter(fromChapterStart: true)
        let passage = try XCTUnwrap(loaded?.passages.first { $0.text == "An English book." })
        _ = try await view.evaluateJavaScript("""
            window.contents = document.body.innerHTML;
            const original = document.createRange();
            original.selectNodeContents(document.querySelector('h1'));
            getSelection().addRange(original);
            window.other = new Highlight(original.cloneRange());
            CSS.highlights.set('another-annotation', other);
            true
            """)
        reader.showNarrationPassage(passage.locator)
        let first = try await word(in: view)
        XCTAssertEqual(first, "An")
        reader.updateNarrationProgress(0.5)
        let middle = try await word(in: view)
        XCTAssertEqual(middle, "English")
        reader.updateNarrationProgress(1)
        reader.showNarrationPassage(passage.locator, follow: true)
        let last = try await word(in: view)
        XCTAssertEqual(last, "book")
        reader.showNarrationPassage(nil)
        reader.updateNarrationProgress(0.5)
        let preserved = try await view.evaluateJavaScript("""
            contents === document.body.innerHTML && getSelection().toString() === 'Opening' &&
            CSS.highlights.get('another-annotation') === other &&
            ['kodi-narration', 'kodi-narration-word', 'kodi-narration-next'].every(k => !CSS.highlights.get(k).size)
            """)
        XCTAssertEqual(preserved as? Bool, true)
        XCTAssertTrue(reader.annotations.isEmpty)
    }

    @MainActor
    func testFollowingTurnsMidSentenceWithoutChangingItsLocator() async throws {
        let (reader, view) = try open(chapter: 1)
        defer { reader.tearDown() }
        let loaded = await reader.narrationChapter(fromChapterStart: true)
        let passage = try XCTUnwrap(loaded?.passages.first { $0.text.hasPrefix("word ") })
        reader.settings.fontSize = 36
        try await Task.sleep(for: .milliseconds(350))
        reader.showNarrationPassage(passage.locator, follow: true)
        let start = try await view.evaluateJavaScript("scrollX")
        reader.updateNarrationProgress(1)
        let end = try await view.evaluateJavaScript("scrollX")
        XCTAssertGreaterThan(try XCTUnwrap(end as? Double), try XCTUnwrap(start as? Double))
        reader.updateNarrationProgress(0)
        let back = try await view.evaluateJavaScript("scrollX")
        XCTAssertEqual(back as? Double, start as? Double)
        let reflowed = await reader.narrationChapter(fromChapterStart: true)
        XCTAssertEqual(reflowed?.passages.first { $0.text.hasPrefix("word ") }, passage)
    }

    @MainActor
    func testFollowingDuringChapterLoadAndReflowUsesTheLatestCue() async throws {
        let (reader, view) = try open(chapter: 0)
        defer { reader.tearDown() }
        let cover = await reader.narrationChapter()
        XCTAssertEqual(cover?.passages.count, 0)
        let book = try XCTUnwrap(reader.book)
        let prepared = try await ReaderController.narrationChapter(in: book, chapter: 1)
        let last = try XCTUnwrap(prepared.passages.last)
        reader.showNarrationPassage(last.locator, follow: false)
        XCTAssertEqual(reader.spineIndex, 0)
        reader.showNarrationPassage(prepared.passages[0].locator, follow: true)
        reader.showNarrationPassage(last.locator, follow: true)
        reader.updateNarrationProgress(1)
        let loaded = await reader.narrationChapter(fromChapterStart: true)
        XCTAssertEqual(loaded, prepared)
        let current = try await word(in: view)
        XCTAssertEqual(current, "ending")
        let visible = await reader.narrationChapter()
        XCTAssertGreaterThan(visible?.index ?? 0, 0)
        reader.settings.fontSize += 6
        try await Task.sleep(for: .milliseconds(350))
        let inView = try await view.evaluateJavaScript("""
            (() => {
                const rect = [...CSS.highlights.get('kodi-narration-word')][0].getClientRects()[0];
                return scrollX > 0 && rect.left >= 0 && rect.left < innerWidth;
            })()
            """)
        XCTAssertEqual(inView as? Bool, true)
        reader.showNarrationPassage(prepared.passages[0].locator, follow: false)
        reader.updateNarrationProgress(1)
        let after = try await view.evaluateJavaScript("scrollX")
        XCTAssertGreaterThan(after as? Double ?? 0, 0)
    }

    @MainActor
    private func word(in view: WKWebView) async throws -> String? {
        try await view.evaluateJavaScript("[...CSS.highlights.get('kodi-narration-word')][0]?.toString() || ''") as? String
    }

    private static let longSentence = String(repeating: "word ", count: 150) + "final."

    @MainActor
    private func open(chapter: Int, filename: String = "text.xhtml", blockScript: Bool = false) throws -> (ReaderController, WKWebView) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).epub")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let archive = try Archive(url: url, accessMode: .create)
        let policy = blockScript ? #"<meta http-equiv="Content-Security-Policy" content="script-src 'none'"/>"# : ""
        let entries = [
            "mimetype": "application/epub+zip",
            "META-INF/container.xml": """
                <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container" version="1.0">
                <rootfiles><rootfile full-path="content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
                """,
            "content.opf": """
                <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
                <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Listening</dc:title><dc:identifier id="id">\(UUID())</dc:identifier></metadata>
                <manifest><item id="a" href="cover.xhtml" media-type="application/xhtml+xml"/><item id="b" href="\(filename)" media-type="application/xhtml+xml"/></manifest>
                <spine><itemref idref="a"/><itemref idref="b"/></spine></package>
                """,
            "cover.xhtml": """
                <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Cover</title></head><body><nav>Cover</nav><svg xmlns="http://www.w3.org/2000/svg"><text>Art</text></svg></body></html>
                """,
            filename: """
                <html xmlns="http://www.w3.org/1999/xhtml" xml:lang="en-GB">
                <head>\(policy)<title>Chapter</title></head><body>
                <h1>Opening</h1><p>An Eng<em>lish</em> book.<a role="doc-noteref">Ignore</a> Read 3,000<br/>pages.</p>
                <p aria-hidden="true">Ignore</p><button>Ignore</button><p>A 10 m<sup>2</sup> room.<sup><a href="#x">42</a></sup></p>
                <p>   Café    🌿   co&#173;operate<sup>[3]</sup>   next.</p>
                <p>\(Self.longSentence)</p>\(String(repeating: "<p>More to read.</p>", count: 90))
                <p>The very last ending.</p></body></html>
                """
        ]
        for (path, text) in entries {
            let bytes = Data(text.utf8)
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(bytes.count)) { position, size in
                bytes.subdata(in: Int(position)..<(Int(position) + size))
            }
        }
        let reader = ReaderController()
        let view = reader.makeWebView(for: try EPUBBook(fileURL: url))
        view.frame = CGRect(x: 0, y: 0, width: 720, height: 540)
        reader.updateViewport(width: 720, height: 540)
        reader.start(at: Locator(spineIndex: chapter, start: TextPosition(elementPath: [], offset: 0)), annotations: [])
        return (reader, view)
    }
}
