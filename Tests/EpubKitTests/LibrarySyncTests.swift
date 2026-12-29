import CloudKit
import XCTest
@testable import EpubKit

private enum TestCallbackContext {
    @TaskLocal static var active = false
}

@MainActor
private final class TestCloud {
    var entities: [String: SyncEntity] = [:]
    var versions: [String: Data] = [:]
    var chunks: [String: Data] = [:]
    var chunkReferences = Set<String>()
    var revision = 0
}

@MainActor
private final class TestTransport: SyncTransport {
    var onEvent: ((SyncTransportEvent) async throws -> Void)?
    let cloud: TestCloud
    var account = "test-account"
    var aiEnabled = false
    var seen: [String: Data] = [:]
    var uploads = 0
    var downloads = 0
    var error: Error?
    var failDownloadAfter: Int?
    var callbackContexts: [Bool] = []
    var collectedTombstones: [SyncEntity] = []
    init(_ cloud: TestCloud) { self.cloud = cloud }
    func accountID() async throws -> String { if let error { throw error }; return account }
    func configure(aiEnabled: Bool, states: [String: Data]) async throws { self.aiEnabled = aiEnabled }
    func fetch() async throws {
        callbackContexts.append(TestCallbackContext.active)
        for entity in cloud.entities.values.sorted(by: { $0.kind == .book && $1.kind != .book }) {
            if entity.kind == .chat && !aiEnabled { continue }
            let version = cloud.versions[entity.id]!
            if seen[entity.id] != version {
                try await onEvent?(.received(entity, serverFields: version)); seen[entity.id] = version
            }
        }
    }
    func send(_ entities: [SyncEntity], serverFields: [String: Data]) async throws {
        callbackContexts.append(TestCallbackContext.active)
        for entity in entities {
            XCTAssertTrue(entity.kind != .chat || aiEnabled)
            if let server = cloud.entities[entity.id], cloud.versions[entity.id] != serverFields[entity.id] {
                try await onEvent?(.received(server, serverFields: cloud.versions[entity.id]!))
            } else {
                cloud.revision += 1
                let version = Data(String(cloud.revision).utf8)
                cloud.entities[entity.id] = entity; cloud.versions[entity.id] = version; seen[entity.id] = version
                try await onEvent?(.acknowledged(entity, serverFields: version))
            }
        }
    }
    func uploadChunk(hash: String, file: URL, scope: String, bookID: String, blobHash: String, index: Int) async throws {
        uploads += 1; cloud.chunks[hash] = try Data(contentsOf: file)
        cloud.chunkReferences.insert("\(scope):\(blobHash):\(hash)")
    }
    func downloadChunk(hash: String, to file: URL, scope: String, blobHash: String) async throws {
        downloads += 1
        if let failDownloadAfter, downloads > failDownloadAfter { throw CKError(.networkFailure) }
        guard cloud.chunkReferences.contains("\(scope):\(blobHash):\(hash)") else { throw SyncFailure.corruptAsset }
        guard let data = cloud.chunks[hash] else { throw SyncFailure.corruptAsset }
        try data.write(to: file, options: .atomic)
    }
    func collectDeletedAssets(_ tombstones: [SyncEntity]) async throws { collectedTombstones += tombstones }
    func stop() async {}
}

@MainActor
final class LibrarySyncTests: XCTestCase {
    private var roots: [URL] = []
    func testListeningConvergesAcrossDevicesDespiteOfflineEditsAndClears() async throws {
        let cloud = TestCloud(), a = try store(), b = try store(), c = try store()
        let book = try book(in: a, file: Data("a book".utf8))
        let identity = try XCTUnwrap(book.cloudIdentity)
        let one = ListeningCursor(spineIndex: 1, index: 2, offset: 40, endOffset: 90, fraction: 0.375)
        let two = ListeningCursor(spineIndex: 1, index: 9, offset: 215, endOffset: 285, fraction: 0.7)
        let initial = ListeningState(resume: .init(updatedAt: 11, cursor: one),
                                     bookmarks: [.init(id: "pin", updatedAt: 10, cursor: one)])
        try a.updateAndFlush(book.id) { $0.listening = initial; $0.progress = 0.75 }
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud))
        let sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        let sc = LibrarySyncCoordinator(store: c, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .booksAndNotes)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        await sc.setPreferences(.init(mode: .booksAndNotes)); try await settle(sc)
        let bID = try XCTUnwrap(b.record(cloudIdentity: identity)?.id)
        XCTAssertEqual(b.record(for: bID)?.listening, initial)
        XCTAssertEqual(c.record(cloudIdentity: identity)?.listening, initial)
        // A second device listens further and removes a pin. The third has an
        // earlier playhead but adds a different pin while offline.
        try b.updateAndFlush(bID) {
            $0.listening = .init(resume: .init(updatedAt: 30, cursor: two),
                                 bookmarks: [.init(id: "pin", updatedAt: 31)])
        }
        try c.updateAndFlush(identity) {
            $0.listening?.resume = .init(updatedAt: 25, cursor: one)
            $0.listening?.bookmarks.append(.init(id: "second", updatedAt: 40, cursor: one))
        }
        try await run(sb); try await run(sc); try await run(sa); try await run(sb)
        let expected = ListeningState(resume: .init(updatedAt: 30, cursor: two),
            bookmarks: [.init(id: "second", updatedAt: 40, cursor: one), .init(id: "pin", updatedAt: 31)])
        for store in [a, b, c] {
            let record = try XCTUnwrap(store.record(cloudIdentity: identity))
            XCTAssertEqual(record.listening, expected)
            XCTAssertEqual(record.progress, 0.75)
            XCTAssertTrue(record.bookmarks.isEmpty)
        }
        let wire = try XCTUnwrap(cloud.entities["listening:\(identity):state"])
        XCTAssertEqual(try wire.value(ListeningState.self), expected)
        XCTAssertEqual(CloudKitSyncTransport.zoneName(for: .listening), "KodiListeningV1")
        XCTAssertTrue(CloudKitSyncTransport.metadataFetchScope(aiEnabled: false)
            .contains(CKRecordZone.ID(zoneName: "KodiListeningV1")))
        // A deliberate rewind beats a stale greater position. Completion has
        // its own timestamp and a later bookmark never revives playback.
        try a.updateAndFlush(book.id) { $0.listening?.resume = .init(updatedAt: 50, cursor: one) }
        try await run(sa); try await run(sb)
        XCTAssertEqual(b.record(for: bID)?.listening?.resume?.cursor, one)
        try b.updateAndFlush(bID) { $0.listening?.resume = .init(updatedAt: 60) }
        try await run(sb)
        try c.updateAndFlush(identity) { $0.listening?.bookmarks.append(.init(id: "third", updatedAt: 70, cursor: two)) }
        try await run(sc); try await run(sa)
        XCTAssertEqual(a.record(for: book.id)?.listening?.resume, .init(updatedAt: 60))
        XCTAssertEqual(a.record(for: book.id)?.listening?.bookmarks.first?.id, "third")
        let count = cloud.revision
        try await run(sa); try await run(sb); try await run(sc)
        XCTAssertEqual(cloud.revision, count, "An unchanged cursor should not trigger writes")
        try sa.deleteEverywhere(book); try await run(sa); try await run(sb)
        XCTAssertEqual(cloud.entities[wire.id]?.deleted, true)
        XCTAssertNil(b.record(cloudIdentity: identity))
    }

    func testListeningTieBreaksAndInvalidRanges() throws {
        let low = ListeningCursor(spineIndex: 1, index: 8, offset: 114, endOffset: 208, fraction: 0.4)
        let high = ListeningCursor(spineIndex: 1, index: 8, offset: 114, endOffset: 208, fraction: 0.8)
        let a = ListeningState(resume: .init(updatedAt: 4, cursor: low), bookmarks: [.init(id: "a", updatedAt: 6)])
        let b = ListeningState(resume: .init(updatedAt: 4, cursor: high), bookmarks: [.init(id: "a", updatedAt: 6, cursor: high)])
        XCTAssertEqual(a.merged(with: b), b.merged(with: a))
        XCTAssertEqual(a.merged(with: b).resume?.cursor, high)
        XCTAssertNil(a.merged(with: b).bookmarks.first?.cursor)
        XCTAssertFalse(ListeningCursor(spineIndex: 0, index: 2, offset: 5, endOffset: 3).isValid)
        XCTAssertFalse(ListeningCursor(spineIndex: 0, index: 2, fraction: 1.1).isValid)
        XCTAssertFalse(ListeningCursor(spineIndex: -1, index: 0).isValid)
    }

    func testReminderUpgradeRecollectsPreviouslyCollectedBookDeletionOnce() async throws {
        let cloud = TestCloud(), local = try store()
        let deletion = SyncEntity(bookID: "deleted-book", kind: .book, key: "metadata",
            body: Data(), deviceID: "old-mac", deleted: true)
        cloud.entities[deletion.id] = deletion; cloud.versions[deletion.id] = Data("1".utf8)
        var journal = SyncJournal()
        journal.preferences = .init(mode: .notesOnly)
        journal.accountID = "test-account"
        journal.local = [deletion.id: deletion]; journal.base = [deletion.id: deletion]
        journal.collectedTombstones = [SyncCoding.hash(try SyncCoding.encode(deletion))]
        let path = local.rootDirectory.appendingPathComponent("Sync/journal.json")
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try SyncCoding.encode(journal).write(to: path)
        let transport = TestTransport(cloud)
        let coordinator = LibrarySyncCoordinator(store: local, transport: transport)
        try await run(coordinator)
        XCTAssertEqual(transport.collectedTombstones, [deletion])
        let saved = try JSONDecoder().decode(SyncJournal.self, from: Data(contentsOf: path))
        XCTAssertEqual(saved.reminderCleanupVersion, 1)
        XCTAssertTrue(saved.collectedTombstones?.contains(SyncCoding.hash(try SyncCoding.encode(deletion))) == true)
        await coordinator.stop()
        let nextTransport = TestTransport(cloud)
        let restarted = LibrarySyncCoordinator(store: local, transport: nextTransport)
        try await run(restarted)
        XCTAssertTrue(nextTransport.collectedTombstones.isEmpty)
    }

    func testReminderCreateCompleteReopenAndDeleteSyncAcrossLibraries() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let original = note(), local = try book(in: a, with: original)
        let reminder = ResearchReminder(title: "Research database sharding", source: .note,
            locator: original.locator, quotedText: original.text, annotationID: original.id)
        try a.updateAndFlush(local.id) { $0.reminders = [reminder] }
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud))
        let sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        let bID = try XCTUnwrap(b.record(cloudIdentity: local.cloudIdentity!)?.id)
        XCTAssertEqual(b.record(for: bID)?.reminders, [reminder])
        try a.renameBook(local.id, to: "Renamed book")
        try await run(sa); try await run(sb)
        XCTAssertEqual(b.record(for: bID)?.title, "Renamed book")
        XCTAssertEqual(b.record(for: bID)?.reminders, [reminder])
        try b.updateAndFlush(bID) { $0.reminders[0].completedAt = Date(); $0.annotations.removeAll() }
        try await run(sb); try await run(sa)
        XCTAssertTrue(try XCTUnwrap(a.record(for: local.id)?.reminders.first).isCompleted)
        XCTAssertEqual(a.record(for: local.id)?.reminders.first?.quotedText, original.text)
        try a.updateAndFlush(local.id) { $0.reminders[0].completedAt = nil }
        try await run(sa); try await run(sb)
        XCTAssertFalse(try XCTUnwrap(b.record(for: bID)?.reminders.first).isCompleted)
        try a.updateAndFlush(local.id) { $0.reminders.removeAll() }
        try await run(sa); try await run(sb)
        XCTAssertTrue(try XCTUnwrap(b.record(for: bID)).reminders.isEmpty)
        XCTAssertTrue(cloud.entities.values.contains { $0.kind == .reminder && $0.deleted })
    }

    func testReminderUndoAfterSyncedDeletionRestoresItsOriginalIdentity() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let local = try book(in: a)
        var reminder = ResearchReminder(title: "Research later", locator: .startOfBook())
        try a.updateAndFlush(local.id) { $0.reminders = [reminder] }
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud))
        let sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        let bID = try XCTUnwrap(b.record(cloudIdentity: local.cloudIdentity!)?.id)
        try a.updateAndFlush(local.id) { $0.reminders.removeAll() }
        try await run(sa); try await run(sb)
        XCTAssertTrue(try XCTUnwrap(b.record(for: bID)).reminders.isEmpty)
        reminder.modifiedAt = Date()
        try a.updateAndFlush(local.id) { $0.reminders = [reminder] }
        try await run(sa); try await run(sb)
        XCTAssertEqual(b.record(for: bID)?.reminders, [reminder])
        let entities = cloud.entities.values.filter { $0.kind == .reminder }
        XCTAssertEqual(entities.count, 1)
        XCTAssertFalse(try XCTUnwrap(entities.first).deleted)
    }

    func testWholeBookDeletionPreservesConcurrentOfflineReminder() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let local = try book(in: a)
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud))
        let sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        let bID = try XCTUnwrap(b.record(cloudIdentity: local.cloudIdentity!)?.id)
        let reminder = ResearchReminder(title: "Offline research", source: .page, locator: .startOfBook())
        try b.updateAndFlush(bID) { $0.reminders.append(reminder) }; sb.checkpoint()
        try sa.deleteEverywhere(local); try await run(sa); try await run(sb)
        XCTAssertNil(b.record(cloudIdentity: local.cloudIdentity!))
        let recovered = try XCTUnwrap(b.allBooks().first)
        XCTAssertEqual(recovered.reminders, [reminder])
        XCTAssertTrue(recovered.title.hasPrefix("Recovered version:"))
        XCTAssertNil(recovered.cloudIdentity)
    }

    func testNativeFetchScopeNeverIncludesAssetsOrDisabledHistory() {
        let library = CKRecordZone.ID(zoneName: CloudKitSyncTransport.libraryZone)
        let history = CKRecordZone.ID(zoneName: CloudKitSyncTransport.chatZone)
        let assets = CKRecordZone.ID(zoneName: CloudKitSyncTransport.assetZone)
        for enabled in [false, true] {
            let scope = CloudKitSyncTransport.metadataFetchScope(aiEnabled: enabled)
            XCTAssertTrue(scope.contains(library))
            XCTAssertEqual(scope.contains(history), enabled)
            XCTAssertFalse(scope.contains(assets))
            let narrower = CloudKitSyncTransport.metadataFetchScope(aiEnabled: enabled, requested: .zoneIDs([library, assets]))
            XCTAssertTrue(narrower.contains(library))
            XCTAssertFalse(narrower.contains(history))
            XCTAssertFalse(narrower.contains(assets))
        }
    }
    func testScheduledSyncDoesNotInheritTransportCallbackContext() async throws {
        let cloud = TestCloud(), local = try store()
        _ = try book(in: local, with: note())
        let transport = TestTransport(cloud), coordinator = LibrarySyncCoordinator(store: local, transport: transport)
        await TestCallbackContext.$active.withValue(true) {
            await coordinator.setPreferences(.init(mode: .notesOnly))
        }
        try await settle(coordinator)
        XCTAssertFalse(transport.callbackContexts.isEmpty)
        XCTAssertFalse(transport.callbackContexts.contains(true), "CloudKit forbids calling an engine from an inherited delegate context")
    }
    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }
    private func store() throws -> LibraryStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kodi-sync-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        return LibraryStore(fileURL: root.appendingPathComponent("library.json"))
    }
    private func note(_ text: String = "first") -> Annotation {
        Annotation(locator: Locator(spineIndex: 0, start: TextPosition(elementPath: [0], offset: 0)), text: "quote", note: text)
    }
    private func book(in store: LibraryStore, with note: Annotation? = nil, file: Data? = nil) throws -> BookRecord {
        var record = BookRecord(id: "local-book", title: "Book", author: "Author")
        record.annotations = note.map { [$0] } ?? []
        record.cloudIdentity = "epub-sha256:" + String(repeating: "a", count: 64)
        if let file {
            let source = store.rootDirectory.appendingPathComponent("source.epub")
            try file.write(to: source)
            record.cloudIdentity = try BlobManifest.bookIdentity(file: source, kind: .epub)
            _ = try store.importBook(from: source, bookID: record.id)
            record.importedRelativePath = LibraryStore.relativeImportedPath(for: record.id)
        }
        store.upsert(record); try store.checkpoint(); return record
    }
    private func settle(_ sync: LibrarySyncCoordinator) async throws {
        for _ in 0..<200 {
            await Task.yield()
            if sync.status.phase != .syncing { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(sync.status.phase, .synced, sync.status.message ?? "")
    }
    private func run(_ sync: LibrarySyncCoordinator) async throws {
        sync.syncNow(); try await settle(sync)
    }
    func testImportDateSyncsAndRemainsStableAfterReading() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let local = try book(in: a)
        let added = Date(timeIntervalSinceReferenceDate: 1000)
        try a.updateAndFlush(local.id) { $0.addedAt = added }
        var time = Date()
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud), now: { time })
        let sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud), now: { time })
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        let received = try XCTUnwrap(b.record(cloudIdentity: local.cloudIdentity!))
        XCTAssertEqual(received.addedAt, added)
        let lastRead = Date(timeIntervalSinceReferenceDate: 3000)
        try b.updateAndFlush(received.id) { $0.lastOpenedAt = lastRead }
        time = time.addingTimeInterval(31)
        try await run(sb); try await run(sa)
        XCTAssertEqual(a.record(for: local.id)?.addedAt, added)
        XCTAssertEqual(b.record(for: received.id)?.addedAt, added)
        XCTAssertEqual(a.record(for: local.id)?.lastOpenedAt, lastRead)
    }

    func testNotesSyncAcrossTwoStoresWithoutBooksOrAITransfers() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let note = note(), local = try book(in: a, with: note, file: Data("book".utf8))
        a.update(local.id) { $0.chats = [ChatThread(messages: [ChatMessage(role: .user, text: "private")])] }
        try a.checkpoint()
        let ta = TestTransport(cloud), tb = TestTransport(cloud)
        let sa = LibrarySyncCoordinator(store: a, transport: ta), sb = LibrarySyncCoordinator(store: b, transport: tb)
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        let received = try XCTUnwrap(b.record(cloudIdentity: local.cloudIdentity!))
        XCTAssertEqual(received.annotations.first?.note, "first")
        XCTAssertNil(received.chatMessages); XCTAssertNil(received.chats)
        XCTAssertNil(b.existingImportedURL(for: received)); XCTAssertEqual(ta.uploads, 0); XCTAssertEqual(tb.downloads, 0)
        XCTAssertFalse(cloud.entities.values.contains { $0.kind == .chat })
    }
    func testRenamedTitleSyncsToAnotherLibrary() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let local = try book(in: a, with: note())
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud))
        let sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        try a.renameBook(local.id, to: "My reading copy")
        try await run(sa); try await run(sb)
        let received = try XCTUnwrap(b.record(cloudIdentity: local.cloudIdentity!))
        XCTAssertEqual(received.title, "My reading copy")
        XCTAssertEqual(received.annotations.map(\.id), local.annotations.map(\.id))
        XCTAssertEqual(received.cloudIdentity, local.cloudIdentity)
    }

    func testReadingMarkerCreateMoveDeleteSyncsAsOneBookmark() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let local = try book(in: a)
        let pageBookmark = Bookmark(locator: .startOfBook(), chapterTitle: "Beginning")
        let first = Bookmark(
            locator: Locator(spineIndex: 2, start: TextPosition(elementPath: [1, 0], offset: 14)),
            chapterTitle: "Chapter 3"
        )
        a.update(local.id) {
            $0.bookmarks = [pageBookmark]
            $0.readingMarker = first
        }
        try a.checkpoint()
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud))
        let sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        let received = try XCTUnwrap(b.record(cloudIdentity: local.cloudIdentity!))
        XCTAssertEqual(received.readingMarker?.locator, first.locator)
        XCTAssertEqual(received.pageBookmarks, [pageBookmark])

        let moved = Bookmark(
            locator: Locator(spineIndex: 5, start: TextPosition(elementPath: [4], offset: 9)),
            chapterTitle: "Chapter 6"
        )
        b.update(received.id) { $0.readingMarker = moved }
        sb.checkpoint(); try await run(sb); try await run(sa)
        XCTAssertEqual(a.record(for: local.id)?.readingMarker?.locator, moved.locator)
        XCTAssertEqual(a.record(for: local.id)?.pageBookmarks, [pageBookmark])
        let markerID = "bookmark:\(local.cloudIdentity!):\(Bookmark.readingMarkerID.uuidString)"
        let syncedMarker = try XCTUnwrap(cloud.entities[markerID])
        XCTAssertEqual(try syncedMarker.value(Bookmark.self).locator, moved.locator)
        XCTAssertEqual(cloud.entities.values.filter { $0.kind == .bookmark && !$0.deleted }.count, 2)

        a.update(local.id) { $0.readingMarker = nil }
        sa.checkpoint(); try await run(sa); try await run(sb)
        XCTAssertNil(b.record(for: received.id)?.readingMarker)
        XCTAssertEqual(b.record(for: received.id)?.pageBookmarks, [pageBookmark])
        XCTAssertTrue(try XCTUnwrap(cloud.entities[markerID]).deleted)
    }

    func testReadingMarkerSyncDoesNotWaitForProgressThrottle() async throws {
        let cloud = TestCloud(), store = try store(), local = try book(in: store)
        var time = Date()
        let sync = LibrarySyncCoordinator(store: store, transport: TestTransport(cloud), now: { time })
        await sync.setPreferences(.init(mode: .notesOnly)); try await settle(sync)
        time += 10
        let stoppingPoint = Locator(spineIndex: 3, start: TextPosition(elementPath: [2], offset: 8))
        store.update(local.id) {
            $0.position = .startOfBook()
            $0.progress = 0.5
            $0.readingMarker = Bookmark(locator: stoppingPoint)
        }
        sync.checkpoint(); sync.syncNow()
        try await Task.sleep(for: .milliseconds(100))
        let markerEntity = try XCTUnwrap(cloud.entities.values.first {
            $0.kind == .bookmark && !$0.deleted && (try? $0.value(Bookmark.self).isReadingMarker) == true
        })
        XCTAssertEqual(try markerEntity.value(Bookmark.self).locator, stoppingPoint)
        let positionEntity = try XCTUnwrap(cloud.entities.values.first { $0.kind == .position })
        XCTAssertEqual(try positionEntity.value(SyncedPosition.self).progress, 0)

        time += 21
        try await run(sync)
        XCTAssertEqual(try cloud.entities[positionEntity.id]?.value(SyncedPosition.self).progress, 0.5)
        XCTAssertEqual(store.record(for: local.id)?.readingMarker?.locator, stoppingPoint)
    }

    func testStoppedProviderKeepsItsJournalAndNeverUploadsToOldCloud() async throws {
        let originalCloud = TestCloud(), destinationCloud = TestCloud(), local = try store()
        let book = try book(in: local, with: note())
        let firstJournal = local.rootDirectory.appendingPathComponent("Sync/journal.json")
        let secondJournal = local.rootDirectory.appendingPathComponent("Sync/GoogleDrive/account/journal.json")
        let original = LibrarySyncCoordinator(store: local, transport: TestTransport(originalCloud),
                                              journalURL: firstJournal)
        await original.setPreferences(.init(mode: .notesOnly)); try await settle(original)
        await original.stop()
        local.update(book.id) { $0.annotations[0].note = "after switch" }
        try local.checkpoint()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(originalCloud.entities.values.contains {
            (try? $0.value(SyncedAnnotation.self).annotation.note) == "after switch"
        })
        let destination = LibrarySyncCoordinator(store: local, transport: TestTransport(destinationCloud),
                                                 journalURL: secondJournal)
        await destination.setPreferences(.init(mode: .notesOnly)); try await settle(destination)
        XCTAssertTrue(destinationCloud.entities.values.contains {
            (try? $0.value(SyncedAnnotation.self).annotation.note) == "after switch"
        })
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstJournal.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondJournal.path))
        XCTAssertFalse(originalCloud.entities.values.contains {
            (try? $0.value(SyncedAnnotation.self).annotation.note) == "after switch"
        })
    }
    func testFullLibraryDownloadsOnlyOnDemandAndCanRemoveDownload() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let bytes = Data(repeating: 43, count: BlobManifest.chunkSize + 123)
        let local = try book(in: a, file: bytes)
        let ta = TestTransport(cloud), tb = TestTransport(cloud)
        let sa = LibrarySyncCoordinator(store: a, transport: ta), sb = LibrarySyncCoordinator(store: b, transport: tb)
        await sa.setPreferences(.init(mode: .booksAndNotes)); try await settle(sa)
        await sb.setPreferences(.init(mode: .booksAndNotes)); try await settle(sb)
        var received = try XCTUnwrap(b.record(cloudIdentity: local.cloudIdentity!))
        XCTAssertNil(b.existingImportedURL(for: received)); XCTAssertEqual(tb.downloads, 0)
        let file = try await sb.download(received)
        XCTAssertEqual(try Data(contentsOf: file), bytes); XCTAssertEqual(tb.downloads, 2)
        received = try XCTUnwrap(b.record(for: received.id)); try sb.removeDownload(received)
        XCTAssertNil(b.existingImportedURL(for: received)); XCTAssertNotNil(b.record(for: received.id)?.cloudFile)
        for hash in received.cloudFile!.chunks {
            XCTAssertFalse(FileManager.default.fileExists(atPath: b.rootDirectory.appendingPathComponent("Sync/Chunks/" + hash).path))
        }
        XCTAssertFalse(cloud.entities.values.contains { $0.deleted })
    }
    func testNotesOnlyCannotDownloadPublishedBook() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let local = try book(in: a, file: Data("book".utf8))
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .booksAndNotes)); try await settle(sa)
        let transport = TestTransport(cloud), sb = LibrarySyncCoordinator(store: b, transport: transport)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        let record = try XCTUnwrap(b.record(cloudIdentity: local.cloudIdentity!))
        do { _ = try await sb.download(record); XCTFail("Must require full mode") } catch {}
        XCTAssertEqual(transport.downloads, 0); XCTAssertEqual(transport.uploads, 0)
        XCTAssertNotNil(try cloud.entities.values.first { $0.kind == .book }?.value(SyncedBook.self).file)
    }
    func testOptionalAIHistoryCanBeEnabledLater() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let local = try book(in: a)
        a.update(local.id) { $0.chats = [ChatThread(messages: [ChatMessage(role: .user, text: "question")])] }
        try a.checkpoint()
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud)), sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        XCTAssertFalse(cloud.entities.values.contains { $0.kind == .chat })
        await sa.setPreferences(.init(mode: .notesOnly, syncAIHistory: true)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly, syncAIHistory: true)); try await settle(sb)
        XCTAssertEqual(b.record(cloudIdentity: local.cloudIdentity!)?.chats?.first?.messages.first?.text, "question")
    }
    func testConcurrentNotesKeepDeterministicRecoveryCopy() throws {
        let original = note()
        func entity(_ note: Annotation) throws -> SyncEntity {
            SyncEntity(bookID: "book", kind: .annotation, key: note.id.uuidString, body: try SyncCoding.encode(SyncedAnnotation(annotation: note, drawing: nil)), deviceID: "a")
        }
        let base = try entity(original)
        var a = original, b = original; a.note = "left"; b.note = "right"
        let result = try SyncMerge.resolve(local: entity(a), remote: entity(b), ancestor: base)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(try result[0].value(SyncedAnnotation.self).annotation.note, "right")
        XCTAssertEqual(try result[1].value(SyncedAnnotation.self).annotation.note, "left")
        XCTAssertNotNil(try result[1].value(SyncedAnnotation.self).annotation.recoveredFrom)
        XCTAssertEqual(result[1].id, try SyncMerge.resolve(local: entity(a), remote: entity(b), ancestor: base)[1].id)
    }
    func testCompatibleAnnotationFieldsMerge() throws {
        let original = note()
        func entity(_ note: Annotation) throws -> SyncEntity {
            SyncEntity(bookID: "book", kind: .annotation, key: note.id.uuidString, body: try SyncCoding.encode(SyncedAnnotation(annotation: note, drawing: nil)), deviceID: "a")
        }
        var a = original, b = original; a.note = "changed"; b.color = .blue
        let result = try SyncMerge.resolve(local: entity(a), remote: entity(b), ancestor: entity(original))
        XCTAssertEqual(result.count, 1)
        let value = try result[0].value(SyncedAnnotation.self).annotation
        XCTAssertEqual(value.note, "changed"); XCTAssertEqual(value.color, .blue)
    }
    func testDeletedNoteKeepsConcurrentEditAsRecovery() throws {
        let original = note()
        let base = SyncEntity(bookID: "book", kind: .annotation, key: original.id.uuidString, body: try SyncCoding.encode(SyncedAnnotation(annotation: original, drawing: nil)), deviceID: "a")
        var local = base, remote = base; remote.deleted = true
        var changed = original; changed.note = "offline edit"
        local.body = try SyncCoding.encode(SyncedAnnotation(annotation: changed, drawing: nil))
        let result = try SyncMerge.resolve(local: local, remote: remote, ancestor: base)
        XCTAssertTrue(result[0].deleted); XCTAssertFalse(result[1].deleted)
        XCTAssertEqual(try result[1].value(SyncedAnnotation.self).annotation.note, "offline edit")
    }
    func testChatPrefixExtendsAndDivergenceRecovers() throws {
        let first = ChatMessage(role: .user, text: "question")
        var a = ChatThread(messages: [first]), b = a
        func entity(_ chat: ChatThread) throws -> SyncEntity {
            SyncEntity(bookID: "book", kind: .chat, key: chat.id.uuidString, body: try SyncCoding.encode(chat), deviceID: "a")
        }
        b.messages.append(ChatMessage(role: .assistant, text: "answer"))
        XCTAssertEqual(try SyncMerge.resolve(local: entity(a), remote: entity(b), ancestor: nil).count, 1)
        a.messages.append(ChatMessage(role: .assistant, text: "other"))
        XCTAssertEqual(try SyncMerge.resolve(local: entity(a), remote: entity(b), ancestor: nil).count, 2)
    }
    func testRemoteChangesAreDeferredWhileEditing() async throws {
        let cloud = TestCloud(), a = try store(), b = try store(), original = note()
        let local = try book(in: a, with: original)
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud)), sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        a.update(local.id) { $0.annotations[0].note = "remote" }; sa.checkpoint(); try await run(sa)
        sb.isEditing = { true }; sb.syncNow()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(sb.status.phase, .syncing)
        XCTAssertEqual(b.record(cloudIdentity: local.cloudIdentity!)?.annotations.first?.note, "first")
        sb.isEditing = { false }; sb.resumeDeferredChanges(); try await settle(sb)
        XCTAssertEqual(b.record(cloudIdentity: local.cloudIdentity!)?.annotations.first?.note, "remote")
    }
    func testEditingOneEntityDoesNotBlockOtherBooks() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let local = try book(in: a, with: note())
        var other = BookRecord(id: "second", title: "Second", author: "Author")
        other.cloudIdentity = "epub-sha256:" + String(repeating: "b", count: 64)
        a.upsert(other); try a.checkpoint()
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud))
        let sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        sb.isEntityEditing = { $0.bookID == local.cloudIdentity && $0.kind == .annotation }
        a.update(local.id) { $0.annotations[0].note = "remote" }
        a.update(other.id) { $0.title = "Updated second" }; sa.checkpoint(); try await run(sa)
        sb.syncNow(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(b.record(cloudIdentity: local.cloudIdentity!)?.annotations.first?.note, "first")
        XCTAssertEqual(b.record(cloudIdentity: other.cloudIdentity!)?.title, "Updated second")
        sb.isEntityEditing = { _ in false }; sb.resumeDeferredChanges(); try await settle(sb)
        XCTAssertEqual(b.record(cloudIdentity: local.cloudIdentity!)?.annotations.first?.note, "remote")
    }
    func testFirstEnableEnumeratesBeyondTwelveRecents() async throws {
        let cloud = TestCloud(), store = try store()
        for index in 0..<20 {
            var record = BookRecord(id: "book-\(index)", title: "Book \(index)", author: "Author")
            record.cloudIdentity = "epub-sha256:" + String(format: "%064x", index)
            store.upsert(record)
        }
        try store.checkpoint(); XCTAssertEqual(store.recentBooks().count, 12)
        let sync = LibrarySyncCoordinator(store: store, transport: TestTransport(cloud))
        await sync.setPreferences(.init(mode: .notesOnly)); try await settle(sync)
        XCTAssertEqual(cloud.entities.values.filter { $0.kind == .book }.count, 20)
    }
    func testAdHocBuildUsesLocalLibraryWithoutInitializingCloudKit() async throws {
        let store = try store(), local = try book(in: store, with: note())
        let transport = CloudKitSyncTransport(stagingDirectory: store.rootDirectory.appendingPathComponent("Payloads"), enabled: false)
        let sync = LibrarySyncCoordinator(store: store, transport: transport)
        XCTAssertEqual(sync.preferences.mode, .off)
        await sync.setPreferences(.init(mode: .notesOnly)); try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(sync.status.phase, .unavailable)
        store.update(local.id) { $0.annotations[0].note = "still local" }; sync.checkpoint()
        await sync.setPreferences(.init(mode: .off))
        XCTAssertEqual(store.record(for: local.id)?.annotations.first?.note, "still local")
    }
    func testAccountSwitchPausesWithoutUploadingToNewAccount() async throws {
        let cloud = TestCloud(), store = try store(); _ = try book(in: store)
        let transport = TestTransport(cloud), sync = LibrarySyncCoordinator(store: store, transport: transport)
        await sync.setPreferences(.init(mode: .notesOnly)); try await settle(sync)
        let count = cloud.revision; transport.account = "other-account"; sync.syncNow()
        for _ in 0..<100 { await Task.yield() }
        XCTAssertEqual(sync.preferences.mode, .off); XCTAssertTrue(sync.status.requiresAcknowledgement)
        XCTAssertEqual(cloud.revision, count); XCTAssertEqual(store.allBooks().count, 1)
    }
    func testCloudResetRequiresExplicitReenable() async throws {
        let store = try store(); _ = try book(in: store)
        let transport = TestTransport(TestCloud()), sync = LibrarySyncCoordinator(store: store, transport: transport)
        await sync.setPreferences(.init(mode: .notesOnly)); try await settle(sync)
        try await transport.onEvent?(.cloudReset)
        XCTAssertEqual(sync.preferences.mode, .off); XCTAssertTrue(sync.status.requiresAcknowledgement)
        await sync.setPreferences(.init(mode: .notesOnly))
        XCTAssertEqual(sync.preferences.mode, .off)
    }
    func testTombstonesSurviveRestartAndDoNotResurrectOfflineNotes() async throws {
        let cloud = TestCloud(), a = try store(), b = try store(), original = note()
        let local = try book(in: a, with: original)
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        let sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        a.update(local.id) { $0.annotations = [] }; sa.checkpoint(); try await run(sa)
        let restartedStore = LibraryStore(fileURL: b.rootDirectory.appendingPathComponent("library.json"))
        let restarted = LibrarySyncCoordinator(store: restartedStore, transport: TestTransport(cloud))
        try await run(restarted)
        XCTAssertEqual(restartedStore.record(cloudIdentity: local.cloudIdentity!)?.annotations.count, 0)
        XCTAssertTrue(cloud.entities.values.contains { $0.kind == .annotation && $0.deleted })
    }
    func testWholeBookDeletionKeepsConcurrentOfflineWorkInLocalRecoveryLibrary() async throws {
        let cloud = TestCloud(), a = try store(), b = try store(), original = note()
        let local = try book(in: a, with: original, file: Data("book".utf8))
        let other = try book(in: b, with: original, file: Data("book".utf8))
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud))
        let sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        b.update(other.id) { $0.annotations[0].note = "offline work" }; sb.checkpoint()
        try sa.deleteEverywhere(local); try await run(sa); try await run(sb)
        XCTAssertNil(b.record(cloudIdentity: local.cloudIdentity!))
        let recovered = try XCTUnwrap(b.allBooks().first)
        XCTAssertEqual(recovered.annotations.first?.note, "offline work")
        XCTAssertTrue(recovered.title.hasPrefix("Recovered version:"))
        XCTAssertNotNil(b.existingImportedURL(for: recovered))
        let restartedStore = LibraryStore(fileURL: b.rootDirectory.appendingPathComponent("library.json"))
        let restarted = LibrarySyncCoordinator(store: restartedStore, transport: TestTransport(cloud))
        try await run(restarted)
        XCTAssertEqual(restartedStore.allBooks().count, 1)
        XCTAssertNil(restartedStore.allBooks().first?.cloudIdentity)
        XCTAssertTrue(cloud.entities.values.filter { $0.kind == .book }.allSatisfy(\.deleted))
    }
    func testExplicitReimportUsesFreshAssetRootsAndKeepsTheManifestAfterRestart() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let bytes = Data("book".utf8), local = try book(in: a, file: bytes)
        var time = Date()
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud), now: { time })
        await sa.setPreferences(.init(mode: .booksAndNotes)); try await settle(sa)
        try sa.deleteEverywhere(local); try await run(sa)
        time += 31
        _ = try book(in: a, file: bytes); sa.checkpoint(); try await run(sa)
        let restored = try XCTUnwrap(a.record(cloudIdentity: local.cloudIdentity!))
        XCTAssertNotNil(restored.cloudFile?.generation)
        let sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        await sb.setPreferences(.init(mode: .booksAndNotes)); try await settle(sb)
        let received = try XCTUnwrap(b.record(cloudIdentity: local.cloudIdentity!))
        let file = try await sb.download(received)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        let restarted = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud))
        try await run(restarted)
        let manifest = try XCTUnwrap(a.record(cloudIdentity: local.cloudIdentity!)?.cloudFile)
        XCTAssertEqual(manifest.generation, restored.cloudFile?.generation)
        XCTAssertEqual(try cloud.entities.values.first { $0.kind == .book }?.value(SyncedBook.self).file?.generation, manifest.generation)
    }
    func testAccountReenableDoesNotPublishOldAccountsUndownloadedBookManifest() async throws {
        let oldCloud = TestCloud(), newCloud = TestCloud(), a = try store(), b = try store()
        let local = try book(in: a, file: Data("book".utf8))
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(oldCloud))
        await sa.setPreferences(.init(mode: .booksAndNotes)); try await settle(sa)
        let sb = LibrarySyncCoordinator(store: b, transport: TestTransport(oldCloud))
        await sb.setPreferences(.init(mode: .booksAndNotes)); try await settle(sb)
        XCTAssertNotNil(b.record(cloudIdentity: local.cloudIdentity!)?.cloudFile)
        let transport = TestTransport(newCloud); transport.account = "new-account"
        let changed = LibrarySyncCoordinator(store: b, transport: transport)
        changed.syncNow(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(changed.status.requiresAcknowledgement)
        await changed.setPreferences(.init(mode: .booksAndNotes), acknowledge: true); try await settle(changed)
        XCTAssertNil(b.record(cloudIdentity: local.cloudIdentity!)?.cloudFile)
        XCTAssertNil(try newCloud.entities.values.first { $0.kind == .book }?.value(SyncedBook.self).file)
        XCTAssertEqual(transport.uploads, 0)
    }
    func testPositionThrottleStillAppliesWhenNotesAreEdited() async throws {
        let cloud = TestCloud(), store = try store(), local = try book(in: store, with: note())
        var time = Date()
        let sync = LibrarySyncCoordinator(store: store, transport: TestTransport(cloud), now: { time })
        await sync.setPreferences(.init(mode: .notesOnly)); try await settle(sync)
        time += 10
        store.update(local.id) { $0.progress = 0.5; $0.annotations[0].note = "updated" }
        sync.checkpoint(); sync.syncNow()
        try await Task.sleep(for: .milliseconds(100))
        let position = try XCTUnwrap(cloud.entities.values.first { $0.kind == .position })
        XCTAssertEqual(try position.value(SyncedPosition.self).progress, 0)
        let note = try XCTUnwrap(cloud.entities.values.first { $0.kind == .annotation })
        XCTAssertEqual(try note.value(SyncedAnnotation.self).annotation.note, "updated")
        time += 21
        try await run(sync)
        XCTAssertEqual(try cloud.entities[position.id]?.value(SyncedPosition.self).progress, 0.5)
    }
    func testUnreadableLibraryCannotPublishDeletions() async throws {
        let cloud = TestCloud(), original = try store(); _ = try book(in: original, with: note())
        let first = LibrarySyncCoordinator(store: original, transport: TestTransport(cloud))
        await first.setPreferences(.init(mode: .notesOnly)); try await settle(first)
        let count = cloud.revision
        try Data("damaged JSON".utf8).write(to: original.rootDirectory.appendingPathComponent("library.json"), options: .atomic)
        let damaged = LibraryStore(fileURL: original.rootDirectory.appendingPathComponent("library.json"))
        let sync = LibrarySyncCoordinator(store: damaged, transport: TestTransport(cloud))
        sync.syncNow(); try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(sync.status.phase, .error)
        XCTAssertEqual(cloud.revision, count)
        XCTAssertFalse(cloud.entities.values.contains(where: \.deleted))
    }
    func testEPUBIdentifierCollisionUsesSeparateContentIdentities() async throws {
        let root = try store().rootDirectory, url = URL(string: "https://example.com/edition")!
        let first = root.appendingPathComponent("first.epub"), second = root.appendingPathComponent("second.epub")
        try await ArticleEPUBBuilder.build(ArticleContent(title: "Edition", byline: "Author", sourceURL: url, contentHTML: "<p>First edition</p>"), to: first)
        try await ArticleEPUBBuilder.build(ArticleContent(title: "Edition", byline: "Author", sourceURL: url, contentHTML: "<p>Second edition</p>"), to: second)
        XCTAssertEqual(try EPUBBook(fileURL: first).bookID, try EPUBBook(fileURL: second).bookID)
        let firstID = try BlobManifest.bookIdentity(file: first, kind: .epub)
        let secondID = try BlobManifest.bookIdentity(file: second, kind: .epub)
        XCTAssertNotEqual(firstID, secondID)
        XCTAssertEqual(try EPUBBook(fileURL: second, knownBookID: secondID).bookID, secondID)
        let renamed = root.appendingPathComponent("renamed.epub")
        try FileManager.default.moveItem(at: first, to: renamed)
        XCTAssertEqual(try BlobManifest.bookIdentity(file: renamed, kind: .epub), firstID)
    }
    func testRemotePositionIsNotOverwrittenByFreshMacDefaults() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let local = try book(in: a)
        a.update(local.id) {
            $0.progress = 0.72
            $0.position = Locator(spineIndex: 4, start: TextPosition(elementPath: [2], offset: 7))
        }
        try a.checkpoint()
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud)), sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        XCTAssertEqual(b.record(cloudIdentity: local.cloudIdentity!)?.progress, 0.72)
        XCTAssertEqual(b.record(cloudIdentity: local.cloudIdentity!)?.position?.spineIndex, 4)
        try await run(sa)
        XCTAssertEqual(a.record(for: local.id)?.progress, 0.72)
    }
    func testEditingCannotOverwriteDeferredRemoteNote() async throws {
        let cloud = TestCloud(), a = try store(), b = try store(), original = note()
        let local = try book(in: a, with: original)
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud)), sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        a.update(local.id) { $0.annotations[0].note = "remote" }; sa.checkpoint(); try await run(sa)
        let bID = try XCTUnwrap(b.record(cloudIdentity: local.cloudIdentity!)?.id)
        sb.isEditing = { true }
        b.update(bID) { $0.annotations[0].note = "local draft" }; sb.checkpoint(); sb.syncNow()
        for _ in 0..<100 { await Task.yield() }
        let serverNote = try XCTUnwrap(cloud.entities.values.first { $0.kind == .annotation && !$0.deleted })
        XCTAssertEqual(try serverNote.value(SyncedAnnotation.self).annotation.note, "remote")
        sb.isEditing = { false }; sb.resumeDeferredChanges()
        for _ in 0..<100 { await Task.yield() }
        sb.syncNow(); try await settle(sb)
        XCTAssertEqual(Set(b.record(for: bID)!.annotations.compactMap(\.note)), ["remote", "local draft"])
    }
    func testInterruptedDownloadResumesVerifiedChunks() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let local = try book(in: a, file: Data(repeating: 71, count: BlobManifest.chunkSize + 80))
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .booksAndNotes)); try await settle(sa)
        let transport = TestTransport(cloud), sb = LibrarySyncCoordinator(store: b, transport: transport)
        await sb.setPreferences(.init(mode: .booksAndNotes)); try await settle(sb)
        let record = try XCTUnwrap(b.record(cloudIdentity: local.cloudIdentity!))
        transport.failDownloadAfter = 1
        do { _ = try await sb.download(record); XCTFail("Expected interruption") } catch {}
        XCTAssertNil(b.existingImportedURL(for: record))
        transport.failDownloadAfter = nil
        _ = try await sb.download(record)
        XCTAssertEqual(transport.downloads, 3)
        XCTAssertNotNil(b.existingImportedURL(for: record))
    }
    func testQuotaErrorKeepsPendingNotesAcrossRestart() async throws {
        let cloud = TestCloud(), a = try store(); let local = try book(in: a, with: note())
        let transport = TestTransport(cloud); transport.error = CKError(.quotaExceeded)
        let sa = LibrarySyncCoordinator(store: a, transport: transport)
        await sa.setPreferences(.init(mode: .notesOnly))
        for _ in 0..<100 { await Task.yield() }
        XCTAssertEqual(sa.status.phase, .storageFull)
        XCTAssertEqual(a.record(for: local.id)?.annotations.first?.note, "first")
        let reopened = LibraryStore(fileURL: a.rootDirectory.appendingPathComponent("library.json"))
        let restarted = LibrarySyncCoordinator(store: reopened, transport: TestTransport(cloud))
        try await run(restarted)
        XCTAssertTrue(cloud.entities.values.contains { $0.kind == .annotation && !$0.deleted })
    }
    func testGoogleStorageFailureKeepsPendingNotes() async throws {
        let cloud = TestCloud(), local = try store()
        let record = try book(in: local, with: note())
        let transport = TestTransport(cloud)
        transport.error = DriveAPIError(status: 403, reason: "storageQuotaExceeded", retryAfter: nil)
        let coordinator = LibrarySyncCoordinator(store: local, transport: transport,
            journalURL: local.rootDirectory.appendingPathComponent("Sync/GoogleDrive/account/journal.json"))
        await coordinator.setPreferences(.init(mode: .notesOnly))
        for _ in 0..<100 { await Task.yield() }
        XCTAssertEqual(coordinator.status.phase, .storageFull)
        XCTAssertEqual(local.record(for: record.id)?.annotations.first?.note, "first")
        XCTAssertTrue(cloud.entities.isEmpty)
        await coordinator.stop()
        let resumed = LibrarySyncCoordinator(store: local, transport: TestTransport(cloud),
            journalURL: local.rootDirectory.appendingPathComponent("Sync/GoogleDrive/account/journal.json"))
        try await run(resumed)
        XCTAssertTrue(cloud.entities.values.contains { $0.kind == .annotation && !$0.deleted })
    }
    func testCloudMetadataExcludesLocalSourcePaths() async throws {
        let cloud = TestCloud(), local = try store()
        let book = try book(in: local)
        local.update(book.id) { $0.sourceURL = URL(fileURLWithPath: "/Users/private/book.epub") }
        try local.checkpoint()
        let sync = LibrarySyncCoordinator(store: local, transport: TestTransport(cloud))
        await sync.setPreferences(.init(mode: .notesOnly)); try await settle(sync)
        let uploaded = try XCTUnwrap(cloud.entities.values.first { $0.kind == .book })
        XCTAssertNil(try uploaded.value(SyncedBook.self).sourceURL)
    }
    func testLargeAIHistoryRemainsOptional() async throws {
        let cloud = TestCloud(), a = try store(); let local = try book(in: a)
        a.update(local.id) { $0.chats = [ChatThread(messages: [ChatMessage(role: .assistant, text: String(repeating: "x", count: 2 * 1024 * 1024))])] }
        try a.checkpoint()
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        XCTAssertFalse(cloud.entities.values.contains { $0.kind == .chat })
        await sa.setPreferences(.init(mode: .notesOnly, syncAIHistory: true)); try await settle(sa)
        XCTAssertGreaterThan(cloud.entities.values.first { $0.kind == .chat }!.body.count, 1024 * 1024)
    }
    func testDrawingConflictPreservesBothScenes() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        var original = note(); original.hasDrawing = true
        let local = try book(in: a, with: original)
        a.drawingStore.saveScene(Data("original".utf8), bookID: local.id, annotationID: original.id)
        a.drawingStore.flush(); try a.checkpoint()
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud)), sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        let bID = b.record(cloudIdentity: local.cloudIdentity!)!.id
        a.drawingStore.saveScene(Data("remote".utf8), bookID: local.id, annotationID: original.id)
        a.drawingStore.flush(); sa.checkpoint(); try await run(sa)
        b.drawingStore.saveScene(Data("local".utf8), bookID: bID, annotationID: original.id)
        b.drawingStore.flush(); sb.checkpoint(); try await run(sb)
        let copies = b.record(for: bID)!.annotations
        XCTAssertEqual(copies.count, 2)
        let scenes = copies.compactMap { b.drawingStore.loadScene(bookID: bID, annotationID: $0.id).flatMap { String(data: $0, encoding: .utf8) } }
        XCTAssertEqual(Set(scenes), ["remote", "local"])
    }
    func testHiddenBooksRetainNotesAndCompleteEnumeration() throws {
        let store = try store(), original = note(); let local = try book(in: store, with: original)
        store.hideFromRecents(local.id); try store.checkpoint()
        XCTAssertTrue(store.recentBooks().isEmpty); XCTAssertEqual(store.allBooks().count, 1)
        XCTAssertEqual(store.record(for: local.id)?.annotations.count, 1)
    }
    func testMissingSketchAssetStillSyncsItsNoteAndReference() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let sketch = NoteSketch(title: "Recoverable sketch")
        var original = note("Kept text\n\n" + sketch.markdown)
        original.sketches = [sketch]; original.hasDrawing = true
        let local = try book(in: a, with: original)
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud)), sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        let received = try XCTUnwrap(b.record(cloudIdentity: local.cloudIdentity!)?.annotations.first)
        XCTAssertEqual(received.note, original.note)
        XCTAssertEqual(received.sketches, original.sketches)
        XCTAssertEqual(sa.status.phase, .synced)
        XCTAssertEqual(sb.status.phase, .synced)
    }

    func testMultipleSketchesSyncAndDeleteAsOneNote() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let first = NoteSketch(title: "Sketch 1"), second = NoteSketch(title: "Sketch 2")
        var original = note(first.markdown + "\n\n" + second.markdown)
        original.sketches = [first, second]; original.hasDrawing = true
        let local = try book(in: a, with: original)
        for (index, sketch) in original.sketches.enumerated() {
            try a.drawingStore.replaceSketch(scene: Data("scene-\(index)".utf8), preview: Data("preview-\(index)".utf8), bookID: local.id, annotationID: original.id, sketchID: sketch.id)
        }
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud)), sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        let bID = try XCTUnwrap(b.record(cloudIdentity: local.cloudIdentity!)?.id)
        let received = try XCTUnwrap(b.record(for: bID)?.annotations.first)
        XCTAssertEqual(received.sketches, original.sketches)
        XCTAssertEqual(received.note, original.note)
        for (index, sketch) in original.sketches.enumerated() {
            XCTAssertEqual(b.drawingStore.loadScene(bookID: bID, annotationID: original.id, sketchID: sketch.id), Data("scene-\(index)".utf8))
            XCTAssertEqual(b.drawingStore.loadPreview(bookID: bID, annotationID: original.id, sketchID: sketch.id), Data("preview-\(index)".utf8))
        }
        let entity = try XCTUnwrap(cloud.entities.values.first { $0.kind == .annotation })
        XCTAssertEqual(try entity.value(SyncedAnnotation.self).sketches?.count, 2)
        a.drawingStore.deleteScene(bookID: local.id, annotationID: original.id)
        a.update(local.id) { $0.annotations.removeAll() }; try a.checkpoint()
        sa.checkpoint(); try await run(sa); try await run(sb)
        XCTAssertTrue(b.record(for: bID)!.annotations.isEmpty)
        for sketch in original.sketches {
            XCTAssertNil(b.drawingStore.loadScene(bookID: bID, annotationID: original.id, sketchID: sketch.id))
            XCTAssertNil(b.drawingStore.loadPreview(bookID: bID, annotationID: original.id, sketchID: sketch.id))
        }
    }

    func testMultipleSketchConflictRecoversIndependentIDsAndEveryAsset() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let first = NoteSketch(title: "Edited"), second = NoteSketch(title: "Unchanged")
        var original = note(first.markdown + "\n\n" + second.markdown)
        original.sketches = [first, second]; original.hasDrawing = true
        let local = try book(in: a, with: original)
        for sketch in original.sketches {
            try a.drawingStore.replaceSketch(scene: Data(sketch.title.utf8), preview: Data("preview".utf8), bookID: local.id, annotationID: original.id, sketchID: sketch.id)
        }
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud)), sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        let bID = b.record(cloudIdentity: local.cloudIdentity!)!.id
        try a.drawingStore.replaceSketch(scene: Data("remote".utf8), preview: Data("remote-preview".utf8), bookID: local.id, annotationID: original.id, sketchID: first.id)
        sa.checkpoint(); try await run(sa)
        try b.drawingStore.replaceSketch(scene: Data("local".utf8), preview: Data("local-preview".utf8), bookID: bID, annotationID: original.id, sketchID: first.id)
        sb.checkpoint(); try await run(sb)
        let copies = b.record(for: bID)!.annotations
        XCTAssertEqual(copies.count, 2)
        XCTAssertEqual(Set(copies.flatMap { $0.sketches.map(\.id) }).count, 4, "Recovery must give sketches independent identities")
        var editedScenes = Set<String>()
        for copy in copies {
            XCTAssertEqual(Set(SketchReference.references(in: copy.note ?? "").map(\.id)), Set(copy.sketches.map(\.id)))
            for sketch in copy.sketches {
                let scene = try XCTUnwrap(b.drawingStore.loadScene(bookID: bID, annotationID: copy.id, sketchID: sketch.id))
                XCTAssertNotNil(b.drawingStore.loadPreview(bookID: bID, annotationID: copy.id, sketchID: sketch.id))
                if sketch.title == "Edited" { editedScenes.insert(String(data: scene, encoding: .utf8)!) }
                else { XCTAssertEqual(scene, Data("Unchanged".utf8)) }
            }
        }
        XCTAssertEqual(editedScenes, ["remote", "local"])
    }

    func testAudioRecordingsSyncInNotesOnlyAndRemoveDeletedAssets() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let first = NoteAudio(title: "First thought", duration: 12, waveform: [0.1, 0.8, 0.2])
        let second = NoteAudio(title: "Another thought", duration: 5)
        var original = note("Before\n\n" + first.markdown + "\n\n" + second.markdown)
        original.audioRecordings = [first, second]
        let local = try book(in: a, with: original, file: Data("book file should stay local".utf8))
        let source = a.rootDirectory.appendingPathComponent("recorded.m4a")
        for (index, recording) in original.audioRecordings.enumerated() {
            try Data("audio-\(index)".utf8).write(to: source)
            try a.audioStore.saveRecording(from: source, bookID: local.id, annotationID: original.id, audioID: recording.id)
        }
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud))
        let sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        let received = try XCTUnwrap(b.record(cloudIdentity: local.cloudIdentity!))
        XCTAssertNil(b.existingImportedURL(for: received))
        XCTAssertEqual(received.annotations.first?.audioRecordings, original.audioRecordings)
        for (index, recording) in original.audioRecordings.enumerated() {
            XCTAssertEqual(try Data(contentsOf: b.audioStore.recordingURL(bookID: received.id, annotationID: original.id, audioID: recording.id)), Data("audio-\(index)".utf8))
        }
        a.update(local.id) { record in
            record.annotations[0].audioRecordings = [second]
            record.annotations[0].note = second.markdown
        }
        try a.audioStore.deleteRecording(bookID: local.id, annotationID: original.id, audioID: first.id)
        sa.checkpoint(); try await run(sa); try await run(sb)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.audioStore.recordingURL(bookID: received.id, annotationID: original.id, audioID: first.id).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.audioStore.recordingURL(bookID: received.id, annotationID: original.id, audioID: second.id).path))
        a.update(local.id) { $0.annotations.removeAll() }
        sa.checkpoint(); try await run(sa); try await run(sb)
        XCTAssertTrue(b.record(for: received.id)!.annotations.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.audioStore.recordingURL(bookID: received.id, annotationID: original.id, audioID: second.id).path))
    }

    func testMobileLibrarySyncFinishesWhenMediaDownloadIsUnavailable() async throws {
        let cloud = TestCloud(), mac = try store(), phone = try store()
        let recording = NoteAudio(title: "Recording", duration: 9, transcript: "A saved transcript.")
        let sketch = NoteSketch(title: "Sketch")
        var original = note(recording.markdown + "\n\n" + sketch.markdown)
        original.audioRecordings = [recording]
        original.sketches = [sketch]
        let local = try book(in: mac, with: original, file: Data("book contents".utf8))
        let source = mac.rootDirectory.appendingPathComponent("recording.m4a")
        let audio = Data("audio sidecar".utf8)
        let preview = Data("sketch preview".utf8)
        try audio.write(to: source)
        try mac.audioStore.saveRecording(from: source, bookID: local.id, annotationID: original.id, audioID: recording.id)
        try mac.drawingStore.replaceSketch(scene: Data("sketch scene".utf8), preview: preview, bookID: local.id, annotationID: original.id, sketchID: sketch.id)
        let publisher = LibrarySyncCoordinator(store: mac, transport: TestTransport(cloud))
        await publisher.setPreferences(.init(mode: .booksAndNotes))
        try await settle(publisher)

        let transport = TestTransport(cloud)
        transport.failDownloadAfter = 0
        let receiver = LibrarySyncCoordinator(store: phone, transport: transport, downloadsNoteMediaDuringSync: false)
        await receiver.setPreferences(.init(mode: .booksAndNotes))
        try await settle(receiver)
        let received = try XCTUnwrap(phone.record(cloudIdentity: local.cloudIdentity!))
        XCTAssertNotNil(received.cloudFile)
        XCTAssertEqual(received.annotations.first?.audioRecordings, [recording])
        XCTAssertEqual(received.annotations.first?.sketches, [sketch])
        XCTAssertEqual(transport.downloads, 0)
        do {
            try await receiver.downloadNoteMedia(book: received, annotationID: original.id)
            XCTFail("Media download should report the network error")
        } catch let error as CKError {
            XCTAssertEqual(error.code, .networkFailure)
        }
        transport.failDownloadAfter = nil
        try await receiver.downloadNoteMedia(book: received, annotationID: original.id)
        XCTAssertEqual(try Data(contentsOf: phone.audioStore.recordingURL(bookID: received.id, annotationID: original.id, audioID: recording.id)), audio)
        XCTAssertEqual(phone.drawingStore.loadPreview(bookID: received.id, annotationID: original.id, sketchID: sketch.id), preview)
        try await run(receiver)
        XCTAssertEqual(transport.uploads, 0)
    }

    func testAbsentAudioFileKeepsPublishedManifestWhenNoteIsEdited() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let recording = NoteAudio(title: "Pending audio", duration: 8)
        var original = note(recording.markdown); original.audioRecordings = [recording]
        let local = try book(in: a, with: original)
        let source = a.rootDirectory.appendingPathComponent("recording.m4a")
        try Data("kept audio".utf8).write(to: source)
        try a.audioStore.saveRecording(from: source, bookID: local.id, annotationID: original.id, audioID: recording.id)
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud))
        let sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        let bID = try XCTUnwrap(b.record(cloudIdentity: local.cloudIdentity!)?.id)
        let published = try XCTUnwrap(cloud.entities.values.first { $0.kind == .annotation })
        let manifest = try XCTUnwrap(published.value(SyncedAnnotation.self).audioRecordings?.first?.recording)
        try b.audioStore.deleteRecording(bookID: bID, annotationID: original.id, audioID: recording.id)
        b.update(bID) { $0.annotations[0].note = "More thoughts\n\n" + recording.markdown }
        sb.checkpoint(); try await run(sb)
        let updated = try XCTUnwrap(cloud.entities[published.id]).value(SyncedAnnotation.self)
        XCTAssertEqual(updated.audioRecordings?.first?.recording, manifest)
        XCTAssertEqual(updated.annotation.audioRecordings, [recording])
    }

    func testAudioConflictCopiesIndependentIDsAndRecordingFiles() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let recording = NoteAudio(title: "Thought", duration: 9)
        var original = note(recording.markdown); original.audioRecordings = [recording]
        let local = try book(in: a, with: original)
        let source = a.rootDirectory.appendingPathComponent("recording.m4a")
        try Data("original".utf8).write(to: source)
        try a.audioStore.saveRecording(from: source, bookID: local.id, annotationID: original.id, audioID: recording.id)
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud))
        let sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        let bID = b.record(cloudIdentity: local.cloudIdentity!)!.id
        try Data("remote".utf8).write(to: source)
        try a.audioStore.saveRecording(from: source, bookID: local.id, annotationID: original.id, audioID: recording.id)
        sa.checkpoint(); try await run(sa)
        try Data("local".utf8).write(to: source)
        try b.audioStore.saveRecording(from: source, bookID: bID, annotationID: original.id, audioID: recording.id)
        sb.checkpoint(); try await run(sb)
        let copies = try XCTUnwrap(b.record(for: bID)).annotations
        XCTAssertEqual(copies.count, 2)
        XCTAssertEqual(Set(copies.flatMap { $0.audioRecordings.map(\.id) }).count, 2)
        var audio = Set<Data>()
        for copy in copies {
            XCTAssertEqual(Set(AudioReference.references(in: copy.note ?? "").map(\.id)), Set(copy.audioRecordings.map(\.id)))
            let recording = try XCTUnwrap(copy.audioRecordings.first)
            audio.insert(try Data(contentsOf: b.audioStore.recordingURL(bookID: bID, annotationID: copy.id, audioID: recording.id)))
        }
        XCTAssertEqual(audio, [Data("remote".utf8), Data("local".utf8)])
    }

    func testInterruptedAudioDownloadKeepsLastDurableFileAndRetries() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let recording = NoteAudio(title: "Thought", duration: 7)
        var original = note(recording.markdown); original.audioRecordings = [recording]
        let local = try book(in: a, with: original)
        let source = a.rootDirectory.appendingPathComponent("recording.m4a")
        try Data("old recording".utf8).write(to: source)
        try a.audioStore.saveRecording(from: source, bookID: local.id, annotationID: original.id, audioID: recording.id)
        let ta = TestTransport(cloud), tb = TestTransport(cloud)
        var time = Date()
        let sa = LibrarySyncCoordinator(store: a, transport: ta)
        let sb = LibrarySyncCoordinator(store: b, transport: tb, now: { time })
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        let bID = b.record(cloudIdentity: local.cloudIdentity!)!.id
        let destination = b.audioStore.recordingURL(bookID: bID, annotationID: original.id, audioID: recording.id)
        try Data("new recording".utf8).write(to: source)
        try a.audioStore.saveRecording(from: source, bookID: local.id, annotationID: original.id, audioID: recording.id)
        a.update(local.id) { $0.annotations[0].note = "Updated thought\n\n" + recording.markdown }
        sa.checkpoint(); try await run(sa)
        tb.failDownloadAfter = tb.downloads
        sb.syncNow()
        for _ in 0..<200 {
            await Task.yield()
            if sb.status.phase != .syncing { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(sb.status.phase, .offline)
        XCTAssertEqual(try Data(contentsOf: destination), Data("old recording".utf8))
        XCTAssertEqual(b.record(for: bID)?.annotations.first?.note, original.note)
        tb.failDownloadAfter = nil
        time += 120
        try await run(sb)
        XCTAssertEqual(try Data(contentsOf: destination), Data("new recording".utf8))
        XCTAssertTrue(b.record(for: bID)!.annotations.first!.note!.contains("Updated thought"))
    }

    func testWholeBookDeletionPreservesOfflineAudioInRecoveryLibrary() async throws {
        let cloud = TestCloud(), a = try store(), b = try store()
        let recording = NoteAudio(title: "Kept thought", duration: 4)
        var original = note(recording.markdown); original.audioRecordings = [recording]
        let local = try book(in: a, with: original)
        let source = a.rootDirectory.appendingPathComponent("recording.m4a")
        try Data("recover me".utf8).write(to: source)
        try a.audioStore.saveRecording(from: source, bookID: local.id, annotationID: original.id, audioID: recording.id)
        let sa = LibrarySyncCoordinator(store: a, transport: TestTransport(cloud))
        let sb = LibrarySyncCoordinator(store: b, transport: TestTransport(cloud))
        await sa.setPreferences(.init(mode: .notesOnly)); try await settle(sa)
        await sb.setPreferences(.init(mode: .notesOnly)); try await settle(sb)
        let bID = b.record(cloudIdentity: local.cloudIdentity!)!.id
        b.update(bID) { $0.annotations[0].note = "Offline edit\n\n" + recording.markdown }; sb.checkpoint()
        try sa.deleteEverywhere(local); try await run(sa); try await run(sb)
        XCTAssertNil(b.record(cloudIdentity: local.cloudIdentity!))
        let recovered = try XCTUnwrap(b.allBooks().first)
        XCTAssertTrue(recovered.title.hasPrefix("Recovered version:"))
        XCTAssertEqual(try Data(contentsOf: b.audioStore.recordingURL(bookID: recovered.id, annotationID: original.id, audioID: recording.id)), Data("recover me".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.audioStore.recordingURL(bookID: bID, annotationID: original.id, audioID: recording.id).path))
    }

    func testIdentityIgnoresFilenameAndDistinguishesContents() throws {
        let store = try store(), root = store.rootDirectory
        let a = root.appendingPathComponent("a.epub"), b = root.appendingPathComponent("renamed.epub")
        try Data("one".utf8).write(to: a); try Data("one".utf8).write(to: b)
        XCTAssertEqual(try BlobManifest.bookIdentity(file: a, kind: .epub), try BlobManifest.bookIdentity(file: b, kind: .epub))
        try Data("two".utf8).write(to: b)
        XCTAssertNotEqual(try BlobManifest.bookIdentity(file: a, kind: .epub), try BlobManifest.bookIdentity(file: b, kind: .epub))
    }
    func testCorruptChunkCannotReplaceExistingFile() throws {
        let store = try store(), root = store.rootDirectory
        let source = root.appendingPathComponent("source"), destination = root.appendingPathComponent("destination")
        try Data("new".utf8).write(to: source); try Data("existing".utf8).write(to: destination)
        let manifest = try BlobManifest.describe(source)
        let chunks = root.appendingPathComponent("chunks"); try manifest.stage(source, directory: chunks)
        try Data("corrupt".utf8).write(to: chunks.appendingPathComponent(manifest.chunks[0]))
        XCTAssertThrowsError(try manifest.assemble(directory: chunks, destination: destination))
        XCTAssertEqual(try Data(contentsOf: destination), Data("existing".utf8))
    }
    func testMigrationBacksUpAndLegacyThreadIDsAreStable() throws {
        let store = try store(), messages = [ChatMessage(role: .user, text: "old")]
        var record = BookRecord(id: "old", title: "old", author: ""); record.chatMessages = messages
        store.upsert(record); try store.checkpoint()
        let file = store.rootDirectory.appendingPathComponent("library.json"), before = try Data(contentsOf: file)
        let migrated = LibraryStore(fileURL: file)
        XCTAssertEqual(try Data(contentsOf: store.rootDirectory.appendingPathComponent("library.before-icloud.json")), before)
        XCTAssertEqual(migrated.record(for: "old")?.chats?.first?.id, ChatThread.wrappingLegacyMessages(messages).id)
        XCTAssertEqual(ChatThread.wrappingLegacyMessages(messages).id, ChatThread.wrappingLegacyMessages(messages).id)
    }
}
