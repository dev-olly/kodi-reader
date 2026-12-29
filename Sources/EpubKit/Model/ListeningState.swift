import Foundation

/// A chapter range measured in normalized UTF-16 units, independent of page layout.
/// Only old saves need a passage index or DOM anchor to recover the range.
public struct ListeningCursor: Codable, Equatable, Sendable {
    public var spineIndex: Int
    public var index: Int
    public var offset: Int?
    public var endOffset: Int?
    public var fraction: Double?
    public var start: TextPosition?

    public init(spineIndex: Int, index: Int, offset: Int? = nil, endOffset: Int? = nil,
                fraction: Double? = nil, start: TextPosition? = nil) {
        self.spineIndex = spineIndex
        self.index = index
        self.offset = offset
        self.endOffset = endOffset
        self.fraction = fraction
        self.start = start
    }

    public var isValid: Bool {
        let bounds = 0...Int(Int32.max)
        return bounds.contains(spineIndex) && bounds.contains(index)
            && bounds.contains(offset ?? 0) && bounds.contains(endOffset ?? 0)
            && (endOffset == nil || (offset != nil && (endOffset ?? 0) > (offset ?? 0)))
            && (0...1).contains(fraction ?? 0)
            && bounds.contains(start?.offset ?? 0)
            && (start?.elementPath.allSatisfy(bounds.contains) ?? true)
    }

    fileprivate var order: [Double] {
        [Double(spineIndex), Double(offset ?? -1), Double(endOffset ?? -1), Double(index),
         fraction ?? -1, Double(start?.offset ?? -1)] + (start?.elementPath.map { Double($0) } ?? [])
    }
}

/// Timestamps are Unix milliseconds from the user action, independent of upload
/// time. Clearing a cursor explicitly records completion or bookmark removal.
public struct ListeningResume: Codable, Equatable, Sendable {
    public var updatedAt: Int64
    public var cursor: ListeningCursor?

    public init(updatedAt: Int64, cursor: ListeningCursor? = nil) {
        self.updatedAt = updatedAt
        self.cursor = cursor
    }
}

public struct ListeningBookmark: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var updatedAt: Int64
    public var cursor: ListeningCursor?

    public init(id: String, updatedAt: Int64, cursor: ListeningCursor? = nil) {
        self.id = id
        self.updatedAt = updatedAt
        self.cursor = cursor
    }
}

public struct ListeningState: Codable, Equatable, Sendable {
    public var resume: ListeningResume?
    public var bookmarks: [ListeningBookmark]

    public init(resume: ListeningResume? = nil, bookmarks: [ListeningBookmark] = []) {
        self.resume = resume
        self.bookmarks = bookmarks
    }

    public var isValid: Bool {
        func valid(_ date: Int64, _ cursor: ListeningCursor?) -> Bool {
            (0...9_007_199_254_740_991).contains(date) && (cursor?.isValid ?? true)
        }
        return (resume.map { valid($0.updatedAt, $0.cursor) } ?? true)
            && bookmarks.allSatisfy { !$0.id.isEmpty && valid($0.updatedAt, $0.cursor) }
    }

    /// Mirror Mobile/src/lib/listening.ts. Merge each pin separately so adding
    /// a bookmark offline never moves the playhead or resurrects a removed pin.
    public func merged(with other: ListeningState) -> ListeningState {
        func wins(_ time: Int64, _ cursor: ListeningCursor?, over oldTime: Int64, _ old: ListeningCursor?) -> Bool {
            if time != oldTime { return time > oldTime }
            guard let cursor, let old else { return cursor == nil }
            return old.order.lexicographicallyPrecedes(cursor.order)
        }
        var latest = resume
        if let next = other.resume, let prior = resume {
            if wins(next.updatedAt, next.cursor, over: prior.updatedAt, prior.cursor) { latest = next }
        } else { latest = latest ?? other.resume }
        var pins: [String: ListeningBookmark] = [:]
        for pin in bookmarks + other.bookmarks {
            if let previous = pins[pin.id], !wins(pin.updatedAt, pin.cursor, over: previous.updatedAt, previous.cursor) { continue }
            pins[pin.id] = pin
        }
        return ListeningState(resume: latest, bookmarks: pins.values.sorted {
            $0.updatedAt != $1.updatedAt ? $0.updatedAt > $1.updatedAt : $0.id < $1.id
        })
    }
}
