import EpubKit
import Foundation
import ReaderUI

/// Project the library's latest listening metadata into menus. Keep this
/// separate from the live player so a sync refresh never moves its playhead.
struct ListeningHistory {
    struct Place: Identifiable {
        let id: String
        let cursor: ListeningCursor
        let label: String
        let updatedAt: Int64
    }

    let resume: Place?
    let bookmarks: [Place]

    init(_ state: ListeningState?, chapters: [String]) {
        func place(_ id: String, _ cursor: ListeningCursor?, _ updatedAt: Int64) -> Place? {
            guard let cursor, cursor.isValid, chapters.indices.contains(cursor.spineIndex) else { return nil }
            return Place(id: id, cursor: cursor, label: "\(chapters[cursor.spineIndex]) · Passage \(cursor.index + 1)", updatedAt: updatedAt)
        }
        resume = state?.resume.flatMap { place("resume", $0.cursor, $0.updatedAt) }
        bookmarks = state?.bookmarks.compactMap { place($0.id, $0.cursor, $0.updatedAt) } ?? []
    }

    static var now: Int64 { Int64(Date().timeIntervalSince1970 * 1_000) }

    private func distance(_ place: Place, in chapter: ReaderNarrationChapter,
                          index: Int, fraction: Double) -> Double? {
        guard chapter.passages.indices.contains(index) else { return nil }
        if let start = place.cursor.start, place.cursor.offset == nil {
            let locator = chapter.passages[index].locator
            return locator.spineIndex == place.cursor.spineIndex && locator.start == start ? fraction : nil
        }
        guard let target = chapter.target(for: place.cursor), target.index == index else { return nil }
        return abs(target.fraction - fraction)
    }

    func isBookmarked(in chapter: ReaderNarrationChapter, index: Int) -> Bool {
        bookmarks.contains { distance($0, in: chapter, index: index, fraction: 0) != nil }
    }

    /// Return only changed pins. An independent resume update from another
    /// device must survive adding or removing a bookmark in a paused player.
    func toggle(in chapter: ReaderNarrationChapter, index: Int, fraction: Double) -> [ListeningBookmark] {
        guard let cursor = chapter.cursor(at: index, fraction: fraction) else { return [] }
        // Several phone-sized passages can fit in one Mac passage.
        let closest = bookmarks.compactMap { place in
            distance(place, in: chapter, index: index, fraction: fraction).map { (place, $0) }
        }.min { $0.1 < $1.1 }
        let timestamp = Self.now
        if let closest {
            return [ListeningBookmark(id: closest.0.id, updatedAt: max(timestamp, closest.0.updatedAt + 1))]
        }
        return [ListeningBookmark(id: UUID().uuidString, updatedAt: timestamp, cursor: cursor)]
    }

    /// Enrich legacy DOM anchors only when the corresponding passage is
    /// available. Preserve the original timestamp and ID so a concurrent
    /// deletion or newer playhead always wins over this migration.
    func resolvingLegacy(in chapter: ReaderNarrationChapter) -> ListeningState? {
        func resolve(_ cursor: ListeningCursor?) -> ListeningCursor? {
            guard let cursor, let start = cursor.start, cursor.offset == nil,
                  let target = chapter.target(for: cursor),
                  chapter.passages[target.index].locator.start == start else { return nil }
            return chapter.cursor(at: target.index, fraction: target.fraction)
        }
        let resume = resolve(self.resume?.cursor).map { ListeningResume(updatedAt: 0, cursor: $0) }
        let pins = bookmarks.compactMap { place in
            resolve(place.cursor).map { ListeningBookmark(id: place.id, updatedAt: 0, cursor: $0) }
        }
        return resume == nil && pins.isEmpty ? nil : ListeningState(resume: resume, bookmarks: pins)
    }

    private static func key(_ bookID: String) -> String { "listening.history." + bookID }

    /// Run before the first sync pass. The device may only have an offline
    /// placeholder, so defer chapter validation and DOM mapping until playback.
    static func migrate(in store: LibraryStore, defaults: UserDefaults = .standard) {
        guard store.migrationError == nil else { return }
        var imported: [String] = []
        for book in store.allBooks() where book.documentKind == .epub {
            guard let history = legacy(bookID: book.id, chapters: Int.max, defaults: defaults) else { continue }
            store.update(book.id) { record in
                record.listening = (record.listening ?? ListeningState()).merged(with: history)
            }
            imported.append(book.id)
        }
        guard !imported.isEmpty else { return }
        do {
            try store.checkpoint()
            for bookID in imported { remove(bookID: bookID, defaults: defaults) }
        } catch {
            // Keep the original data. Deterministic IDs make retrying safe.
        }
    }

    static func legacy(bookID: String, chapters: Int, defaults: UserDefaults = .standard) -> ListeningState? {
        struct Legacy: Decodable {
            struct Anchor: Decodable {
                let locator: Locator
                let label: String
            }
            let resume: Anchor?
            let bookmarks: [Anchor]
        }
        guard let data = defaults.data(forKey: key(bookID)),
              let saved = try? JSONDecoder().decode(Legacy.self, from: data) else { return nil }
        func cursor(_ place: Legacy.Anchor) -> ListeningCursor? {
            let locator = place.locator
            guard locator.kind == .epub, (0..<chapters).contains(locator.spineIndex) else { return nil }
            let passage = place.label.split(separator: " ").last.flatMap { Int($0) } ?? 1
            let cursor = ListeningCursor(spineIndex: locator.spineIndex, index: max(1, passage) - 1, start: locator.start)
            return cursor.isValid ? cursor : nil
        }
        let resume = saved.resume.flatMap(cursor).map { ListeningResume(updatedAt: 0, cursor: $0) }
        let pins = saved.bookmarks.compactMap { place -> ListeningBookmark? in
            guard let cursor = cursor(place) else { return nil }
            let start = place.locator.start
            let path = start.elementPath.map(String.init).joined(separator: ".")
            let id = "mac-\(cursor.spineIndex)-\(path)-\(start.offset)"
            return ListeningBookmark(id: id, updatedAt: 0, cursor: cursor)
        }
        return resume == nil && pins.isEmpty ? nil : ListeningState(resume: resume, bookmarks: pins)
    }

    static func remove(bookID: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(bookID))
    }
}
