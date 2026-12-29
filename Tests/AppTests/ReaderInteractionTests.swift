import AppKit
import EpubKit
import ReaderUI
import SwiftUI

@main struct ReaderInteractionTests {
    @MainActor static func main() {
        _ = NSApplication.shared
        testImmediateWorkspacePresentation()
        testWorkspaceRacesAndSaveFailures()
        testPaletteClicks()
        testListeningHistory()
    }

    private static func testListeningHistory() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let titles = ["One", "Part Two"]
        let legacy = """
            {"resume":{"locator":{"spineIndex":1,"start":{"elementPath":[1,3],"offset":12}},"label":"Part Two · Passage 5"},
             "bookmarks":[{"locator":{"spineIndex":1,"start":{"elementPath":[1,3],"offset":12}},"label":"Part Two · Passage 5"}]}
            """
        defaults.set(Data(legacy.utf8), forKey: "listening.history.first")
        assert(ListeningHistory.legacy(bookID: "other", chapters: 2, defaults: defaults) == nil)
        assert(ListeningHistory.legacy(bookID: "first", chapters: 1, defaults: defaults) == nil)
        let imported = ListeningHistory.legacy(bookID: "first", chapters: 2, defaults: defaults)!
        assert(imported == ListeningHistory.legacy(bookID: "first", chapters: 2, defaults: defaults))
        assert(imported.resume?.cursor?.index == 4 && imported.resume?.updatedAt == 0)
        assert(imported.bookmarks.count == 1 && imported.bookmarks[0].cursor?.offset == nil)
        let json = """
            {"passages":[{"text":"Private excerpt","offset":120,"endOffset":135,
             "locator":{"spineIndex":1,"start":{"elementPath":[1,3],"offset":12}}}],"index":0}
            """
        let chapter = try! JSONDecoder().decode(ReaderNarrationChapter.self, from: Data(json.utf8))
        let initial = ListeningHistory(imported, chapters: titles)
        assert(initial.resume?.label == "Part Two · Passage 5")
        let normalized = imported.merged(with: initial.resolvingLegacy(in: chapter)!)
        assert(normalized.bookmarks[0].id == imported.bookmarks[0].id)
        assert(normalized.bookmarks[0].cursor?.offset == 120 && normalized.bookmarks[0].cursor?.endOffset == 135)
        assert(normalized.bookmarks[0].cursor?.start == nil)
        let encoded = try! JSONEncoder().encode(normalized)
        assert(!String(decoding: encoded, as: UTF8.self).contains("Private excerpt"))
        let remote = ListeningResume(updatedAt: 1000, cursor: ListeningCursor(spineIndex: 0, index: 1))
        let merged = normalized.merged(with: ListeningState(resume: remote))
        let history = ListeningHistory(merged, chapters: titles)
        let deletion = history.toggle(in: chapter, index: 0, fraction: 0.5)
        assert(deletion.count == 1 && deletion[0].id == imported.bookmarks[0].id && deletion[0].cursor == nil)
        let removed = merged.merged(with: ListeningState(bookmarks: deletion)).merged(with: imported)
        assert(removed.resume == remote && ListeningHistory(removed, chapters: titles).bookmarks.isEmpty)
        let pins = ListeningHistory(removed, chapters: titles).toggle(in: chapter, index: 0, fraction: 0.25)
        assert(pins.count == 1 && pins[0].id != deletion[0].id && pins[0].cursor?.fraction == 0.25)
        let updated = removed.merged(with: ListeningState(bookmarks: pins))
        assert(updated.resume == remote, "A bookmark on a paused device must preserve the remote cursor")
        assert(ListeningHistory(updated, chapters: titles).bookmarks.first?.label == "Part Two · Passage 1")
        let narrow = ListeningCursor(spineIndex: 1, index: 4, offset: 130, endOffset: 135, fraction: 0.5)
        // A phone's clock may be ahead of the Mac's when a user removes a synced pin.
        let extra = ListeningBookmark(id: "other-pin", updatedAt: ListeningHistory.now + 60_000, cursor: narrow)
        let both = updated.merged(with: ListeningState(bookmarks: [extra]))
        let nearest = ListeningHistory(both, chapters: titles).toggle(in: chapter, index: 0, fraction: 0.9)
        assert(nearest.count == 1 && nearest[0].id == "other-pin" && nearest[0].cursor == nil)
        assert(nearest[0].updatedAt > extra.updatedAt)
        let oneLeft = both.merged(with: ListeningState(bookmarks: nearest))
        assert(ListeningHistory(oneLeft, chapters: titles).bookmarks.map(\.id) == pins.map(\.id))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("library.json")
        let store = LibraryStore(fileURL: url)
        defaults.set(Data(legacy.utf8), forKey: "listening.history.second")
        defaults.set(Data(legacy.utf8), forKey: "listening.history.unknown")
        var first = BookRecord(id: "first", title: "First", author: "")
        first.position = .startOfBook()
        first.listening = ListeningState(resume: remote)
        store.upsert(first)
        store.upsert(BookRecord(id: "second", title: "Second", author: ""))
        ListeningHistory.migrate(in: store, defaults: defaults)
        let reopened = LibraryStore(fileURL: url)
        assert(reopened.record(for: "first")?.position == .startOfBook())
        assert(reopened.record(for: "first")?.listening?.resume == remote)
        assert(reopened.record(for: "first")?.listening?.bookmarks == imported.bookmarks)
        assert(reopened.record(for: "second")?.listening == imported)
        assert(ListeningHistory.legacy(bookID: "first", chapters: 2, defaults: defaults) == nil)
        assert(ListeningHistory.legacy(bookID: "second", chapters: 2, defaults: defaults) == nil)
        assert(ListeningHistory.legacy(bookID: "unknown", chapters: 2, defaults: defaults) == imported)
        print("Listening history bulk migration, normalized ranges, independent remote resume and nearest pin deletion passed")
    }

    @MainActor private static func testImmediateWorkspacePresentation() {
        let state = ReaderWorkspacePresentation()
        var captures: [() -> Void] = []
        var releases: [() -> Void] = []
        var saves = 0
        let prepare: (@escaping () -> Void) -> Void = { captures.append($0) }
        let release: (@escaping () -> Void) -> Void = { releases.append($0) }
        let flush: (@escaping (Bool) -> Void) -> Void = { saves += 1; $0(true) }
        state.request(.notes, prepareLayout: prepare, releaseLayout: release, flushNotes: flush)
        assert(state.visible == .notes && state.isPreparingLayout,
               "The first click must show Notes synchronously, even while WebKit is delayed")
        assert(saves == 0 && captures.count == 1)
        for _ in 0..<5 {
            state.request(.notes, prepareLayout: prepare, releaseLayout: release, flushNotes: flush)
        }
        assert(captures.count == 1, "Repeated clicks must not restart or cancel the first capture")
        state.request(.reminders, prepareLayout: prepare, releaseLayout: release, flushNotes: flush)
        assert(state.visible == .reminders && state.isPreparingLayout && saves == 1)
        captures[0]()
        assert(state.visible == .reminders && !state.isPreparingLayout,
               "Changing tabs must not orphan a pending page-layout capture")
        state.request(.closed, prepareLayout: prepare, releaseLayout: release, flushNotes: flush)
        assert(releases.count == 1)
        releases[0]()
        assert(state.visible == .closed && !state.isPreparingLayout)
        print("Workspace: first-click presentation precedes WebKit, duplicate clicks are stable, and tab changes preserve the capture")
    }

    @MainActor private static func testWorkspaceRacesAndSaveFailures() {
        let state = ReaderWorkspacePresentation()
        var captures: [() -> Void] = []
        var releases: [() -> Void] = []
        var saves: [(Bool) -> Void] = []
        let prepare: (@escaping () -> Void) -> Void = { captures.append($0) }
        let release: (@escaping () -> Void) -> Void = { releases.append($0) }
        let flush: (@escaping (Bool) -> Void) -> Void = { saves.append($0) }
        state.request(.notes, prepareLayout: prepare, releaseLayout: release, flushNotes: flush)
        state.request(.closed, prepareLayout: prepare, releaseLayout: release, flushNotes: flush)
        assert(state.visible == .notes && releases.isEmpty, "An active note must be saved before closing")
        saves.removeFirst()(true)
        assert(releases.count == 1)
        state.request(.notes, prepareLayout: prepare, releaseLayout: release, flushNotes: flush)
        assert(captures.count == 2 && state.isPreparingLayout)
        captures[0]()
        releases[0]()
        assert(state.visible == .notes && state.isPreparingLayout, "Stale close/capture callbacks cannot hide a reopened editor")
        captures[1]()
        assert(!state.isPreparingLayout)
        state.request(.askAI, prepareLayout: prepare, releaseLayout: release, flushNotes: flush)
        saves.removeFirst()(false)
        assert(state.visible == .notes, "A failed save keeps the current editor visible")
        state.request(.askAI, prepareLayout: prepare, releaseLayout: release, flushNotes: flush)
        assert(saves.count == 1, "The same action must be retryable after a save failure")
        saves.removeFirst()(true)
        assert(state.visible == .askAI)
        print("Workspace: close/reopen races, stale callbacks, and failed-save retry passed")
    }

    @MainActor private static func testPaletteClicks() {
        var notes = 0
        let palette = HighlightPalette(onPick: { _ in }, onAddNote: { notes += 1 }, onAskAI: {},
            onCopy: {}, onDismiss: {}, currentColor: .purple, hasNote: true, hasAttachedContent: true,
            onDelete: {}, onAddReminder: {})
        let host = NSHostingView(rootView: palette.frame(maxWidth: .infinity, maxHeight: .infinity))
        host.frame = NSRect(x: 0, y: 0, width: 1300, height: 160)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        window.makeKey()
        defer { window.contentView = nil; window.orderOut(nil) }
        settle(host)
        settle(host)
        let nativeViews = [host] + descendants(host)
        // SwiftUI's accessibility projection is lazy without an external AX
        // client. Native focus rectangles still give the actual button bounds.
        var targets: [(view: NSView, frame: NSRect)] = []
        for view in nativeViews where abs(view.bounds.height - 32) < 0.1 && view.bounds.width > 0 && view.bounds.width < 180 {
            let frame = view.convert(view.bounds, to: nil)
            if !targets.contains(where: { $0.frame == frame }) { targets.append((view, frame)) }
        }
        targets.sort { $0.frame.minX < $1.frame.minX }
        assert(targets.count > HighlightColor.allCases.count)
        let note = targets[HighlightColor.allCases.count].view
        let frame = note.convert(note.bounds, to: nil)
        assert(frame.height >= 32, "The full 32-point Note label must be clickable")
        window.resignKey()
        var clicks = 0
        for x in [CGFloat(0.15), 0.5, 0.85] {
            for y in [CGFloat(0.1), 0.5, 0.9] {
                let point = NSPoint(x: frame.minX + frame.width * x, y: frame.minY + frame.height * y)
                let before = notes
                let down = mouse(.leftMouseDown, at: point, window: window)
                let up = mouse(.leftMouseUp, at: point, window: window)
                window.sendEvent(down)
                window.sendEvent(up)
                settle(host)
                assert(notes == before + 1, "A single click anywhere in the Note label must trigger exactly one action")
                clicks += 1
            }
        }
        assert(notes == clicks)
        assert(note.convert(note.bounds, to: nil) == frame, "Clicking the palette must not churn its native bounds")
        print("Highlight palette: \(clicks) single clicks across the label, icon gap, and vertical padding all activated Notes")
    }

    @MainActor private static func mouse(_ type: NSEvent.EventType, at point: NSPoint, window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
    }

    @MainActor private static func settle(_ view: NSView) {
        RunLoop.current.run(until: Date().addingTimeInterval(0.04))
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
    }

    @MainActor private static func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }
}
