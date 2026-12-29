import Darwin
import Foundation

// All positions, including file offsets in the cache, are UTF-16 code units.
// Snapshots share unchanged subtrees and never mutate bytes visible to a reader.
struct TextSnapshot: Sendable {
    private let root: Piece?
    static let empty = TextSnapshot(root: nil)

    fileprivate init(root: Piece?) { self.root = root }

    init(_ text: NSString) throws {
        let builder = TextBuilder()
        try builder.appendCharacters(text)
        self = try builder.finish()
    }

    var length: Int { root?.length ?? 0 }
    var lineCount: Int { (root?.breaks ?? 0) + 1 }

    // A position between CR and LF belongs to the line ending in CRLF.
    func line(at offset: Int) throws -> Int {
        guard (0...length).contains(offset) else { throw CocoaError(.fileReadCorruptFile) }
        return try root?.line(at: offset) ?? 0
    }

    func offset(ofLine line: Int) throws -> Int {
        guard (0...lineCount).contains(line) else { throw CocoaError(.fileReadCorruptFile) }
        if line == 0 { return 0 }
        if line == lineCount { return length }
        return try root?.offset(afterBreak: line) ?? 0
    }

    // Invert the scroll estimate line(at: i) + i / columns with one tree
    // descent. The chosen offset may need boundary(at:) before a text read.
    func offset(nearRow row: Int, columns: Int) throws -> Int {
        guard let root, row > 0 else { return 0 }
        let width = max(1, columns)
        guard row <= root.breaks + length / width else { return length }
        return try root.offset(nearRow: row, columns: width, base: 0)
    }

    // Adjust a tentative viewport edge without splitting a scalar or CRLF.
    func boundary(at offset: Int, forward: Bool = false) throws -> Int {
        guard (0...length).contains(offset) else { throw CocoaError(.fileReadCorruptFile) }
        guard let root, offset > 0, offset < length else { return offset }
        let pair = try root.units((offset - 1)..<(offset + 1))
        if isTrail(pair[1]) || (pair[0] == 13 && pair[1] == 10) {
            return forward ? offset + 1 : offset - 1
        }
        return offset
    }

    // Materializes exactly the requested range. Stream bulk operations with
    // forEachChunk so the size of a selection never sets the working set.
    func read(_ range: NSRange) throws -> String {
        let span = try checked(range)
        guard let root, !span.isEmpty else { return "" }
        return String(decoding: try root.units(span), as: UTF16.self)
    }

    func forEachChunk(in range: NSRange? = nil, _ body: (String) throws -> Void) throws {
        let span = try checked(range ?? NSRange(location: 0, length: length))
        guard let root else { return }
        var start = span.lowerBound
        while start < span.upperBound {
            try autoreleasepool {
                let count = min(65_536, span.upperBound - start)
                var units = try root.units(start..<(start + count))
                if start + count < span.upperBound, let last = units.last, isLead(last) || last == 13 {
                    units.removeLast()
                }
                try body(String(decoding: units, as: UTF16.self))
                start += units.count
            }
        }
    }

    func replacing(_ range: NSRange, with replacement: TextSnapshot) throws -> TextSnapshot {
        let span = try checked(range)
        if span.isEmpty && replacement.length == 0 { return self }
        if span.count == length { return replacement }
        // Repeatedly duplicating a shared subtree can grow the logical length
        // far beyond available storage. Keep byte and row arithmetic in Int.
        guard replacement.length <= Int.max / 2 - (length - span.count)
        else { throw CocoaError(.fileReadTooLarge) }
        let before = try root?.part(0..<span.lowerBound)
        let after = try root?.part(span.upperBound..<length)
        let head = try Piece.concat(before, replacement.root)
        return try TextSnapshot(root: Piece.concat(head, after))
    }

    func slice(_ range: NSRange) throws -> TextSnapshot {
        let span = try checked(range)
        return try TextSnapshot(root: root?.part(span))
    }

    private func checked(_ range: NSRange) throws -> Range<Int> {
        guard (0...length).contains(range.location), (0...(length - range.location)).contains(range.length)
        else { throw CocoaError(.fileReadCorruptFile) }
        let end = range.location + range.length
        func checkEdge(_ offset: Int) throws {
            guard let root, offset > 0, offset < length else { return }
            if isTrail(try root.units(offset..<(offset + 1))[0]) { throw CocoaError(.fileReadCorruptFile) }
        }
        try checkEdge(range.location)
        if end != range.location { try checkEdge(end) }
        return range.location..<end
    }
}

// Consume arbitrary decoder chunks without joining them into a full string.
final class TextBuilder {
    private static let pageSize = 16_384
    private var root: Piece?
    private var pending: [UInt16] = []
    private var failure: Error?

    func append(_ text: String) throws {
        try appendCharacters(text as NSString)
    }

    fileprivate func appendCharacters(_ text: NSString) throws {
        if let failure { throw failure }
        let length = text.length
        var start = 0
        while start < length {
            let old = pending.count
            let count = min(Self.pageSize - old, length - start)
            pending.append(contentsOf: repeatElement(0, count: count))
            pending.withUnsafeMutableBufferPointer { destination in
                text.getCharacters(destination.baseAddress! + old, range: NSRange(location: start, length: count))
            }
            start += count
            if pending.count == Self.pageSize {
                if isLead(pending[Self.pageSize - 1]), start < length {
                    pending.append(text.character(at: start))
                    start += 1
                }
                try flush()
            }
        }
    }

    func finish() throws -> TextSnapshot {
        if let failure { throw failure }
        try flush()
        return TextSnapshot(root: root)
    }

    private func flush() throws {
        guard !pending.isEmpty else { return }
        do {
            root = try Piece.concat(root, Piece(units: pending))
            pending.removeAll(keepingCapacity: true)
        } catch {
            // A failed decoder or paste must never publish a partial document.
            failure = error
            root = nil
            pending.removeAll()
            throw error
        }
    }
}

private func isLead(_ unit: UInt16) -> Bool { (0xD800...0xDBFF).contains(unit) }
private func isTrail(_ unit: UInt16) -> Bool { (0xDC00...0xDFFF).contains(unit) }

private func isBreak(_ units: [UInt16], _ i: Int) -> Bool {
    switch units[i] {
    case 13: return i + 1 == units.count || units[i + 1] != 10
    case 10, 0x85, 0x2028, 0x2029: return true
    default: return false
    }
}

// A persistent AVL rope. Indexing a line or splitting the tree scans only the
// relevant boundary leaves. Even a document with no newlines has bounded leaves.
fileprivate final class Piece: Sendable {
    private enum Content: Sendable {
        case memory([UInt16])
        case disk(CacheFile, Int)
        case branch(Piece, Piece)
    }

    private let content: Content
    private let first, last: UInt16
    private let height: Int
    let length, breaks: Int

    init(units: [UInt16], source: (CacheFile, Int)? = nil) throws {
        length = units.count
        height = 1
        first = units[0]
        last = units[length - 1]
        var lines = 0
        var expectTrail = false
        for i in units.indices {
            guard isTrail(units[i]) == expectTrail else { throw CocoaError(.fileReadCorruptFile) }
            expectTrail = isLead(units[i])
            if isBreak(units, i) { lines += 1 }
        }
        guard !expectTrail else { throw CocoaError(.fileReadCorruptFile) }
        breaks = lines
        if let (file, start) = source, length > 64 {
            // A split keeps its original disk range. Very short fragments can
            // instead join adjacent typed text and release a large segment.
            content = .disk(file, start)
        } else if length <= 1_024 {
            content = .memory(units)
        } else {
            let (file, start) = try CachePool.shared.append(units)
            content = .disk(file, start)
        }
    }

    private init(_ left: Piece, _ right: Piece) {
        content = .branch(left, right)
        height = 1 + max(left.height, right.height)
        length = left.length + right.length
        first = left.first
        last = right.last
        breaks = left.breaksBefore(right) + right.breaks
    }

    // Count a CRLF straddling two leaves just once, on the LF side. No need
    // to rewrite either leaf when an edit creates or breaks such a pair.
    private func breaksBefore(_ right: Piece) -> Int {
        breaks - (last == 13 && right.first == 10 ? 1 : 0)
    }

    func line(at offset: Int) throws -> Int {
        if offset == 0 || breaks == 0 { return 0 }
        if offset == length { return breaks }
        if case let .branch(left, right) = content {
            if offset < left.length { return try left.line(at: offset) }
            return try left.breaksBefore(right) + right.line(at: offset - left.length)
        }
        let text = try units(0..<(offset + 1))
        var count = 0
        for i in 0..<offset where isBreak(text, i) { count += 1 }
        return count
    }

    func offset(afterBreak n: Int) throws -> Int {
        if case let .branch(left, right) = content {
            let count = left.breaksBefore(right)
            if n <= count { return try left.offset(afterBreak: n) }
            return try left.length + right.offset(afterBreak: n - count)
        }
        let text = try units(0..<length)
        var remaining = n
        for i in text.indices where isBreak(text, i) {
            remaining -= 1
            if remaining == 0 { return i + 1 }
        }
        throw CocoaError(.fileReadCorruptFile)
    }

    func offset(nearRow row: Int, columns: Int, base: Int) throws -> Int {
        if case let .branch(left, right) = content {
            let seam = base + left.length
            let count = left.breaksBefore(right)
            if row <= count + seam / columns {
                return try left.offset(nearRow: row, columns: columns, base: base)
            }
            return try right.offset(nearRow: row - count, columns: columns, base: seam)
        }
        if breaks == 0 { return row * columns }
        let text = try units(0..<length)
        var lines = 0
        for i in text.indices {
            if isBreak(text, i) { lines += 1 }
            let next = base + i + 1
            if lines + next / columns >= row { return next }
        }
        throw CocoaError(.fileReadCorruptFile)
    }

    func units(_ range: Range<Int>) throws -> [UInt16] {
        if case let .memory(text) = content, range.count == length { return text }
        return try Array(unsafeUninitializedCapacity: range.count) { buffer, count in
            try copy(range, to: buffer.baseAddress!)
            count = range.count
        }
    }

    private func copy(_ range: Range<Int>, to output: UnsafeMutablePointer<UInt16>) throws {
        switch content {
        case let .memory(text):
            text.withUnsafeBufferPointer {
                output.initialize(from: $0.baseAddress! + range.lowerBound, count: range.count)
            }
        case let .disk(file, start):
            try file.read(start + range.lowerBound, count: range.count, to: output)
        case let .branch(left, right):
            if range.lowerBound < left.length {
                try left.copy(range.lowerBound..<min(range.upperBound, left.length), to: output)
            }
            if range.upperBound > left.length {
                let start = max(range.lowerBound - left.length, 0)
                let skip = max(left.length - range.lowerBound, 0)
                try right.copy(start..<(range.upperBound - left.length), to: output + skip)
            }
        }
    }

    func part(_ span: Range<Int>) throws -> Piece? {
        if span.isEmpty { return nil }
        if span.count == length { return self }
        switch content {
        case let .branch(left, right):
            if span.upperBound <= left.length { return try left.part(span) }
            let start = max(0, span.lowerBound - left.length)
            let suffix = try right.part(start..<(span.upperBound - left.length))
            if span.lowerBound >= left.length { return suffix }
            return try Self.join(left.part(span.lowerBound..<left.length), suffix)
        case let .disk(file, start):
            return try Piece(units: units(span), source: (file, start + span.lowerBound))
        case .memory:
            return try Piece(units: units(span))
        }
    }

    private var leadingLeaf: Piece {
        if case let .branch(left, _) = content { return left.leadingLeaf }
        return self
    }

    private var trailingLeaf: Piece {
        if case let .branch(_, right) = content { return right.trailingLeaf }
        return self
    }

    // Coalesce small edits at either edge. Repeated typing flushes to disk
    // after about 1,024 UTF-16 units.
    static func concat(_ a: Piece?, _ b: Piece?) throws -> Piece? {
        guard let a, let b else { return a ?? b }
        guard case let .memory(x) = a.trailingLeaf.content, case let .memory(y) = b.leadingLeaf.content
        else { return join(a, b) }
        let prefix = try a.part(0..<(a.length - x.count))
        let suffix = try b.part(y.count..<b.length)
        return try join(join(prefix, Piece(units: x + y)), suffix)
    }

    static func join(_ a: Piece?, _ b: Piece?) -> Piece? {
        guard let a, let b else { return a ?? b }
        if a.height > b.height + 1, case let .branch(left, right) = a.content {
            return balanced(left, join(right, b)!)
        }
        if b.height > a.height + 1, case let .branch(left, right) = b.content {
            return balanced(join(a, left)!, right)
        }
        return Piece(a, b)
    }

    private static func balanced(_ a: Piece, _ b: Piece) -> Piece {
        if a.height > b.height + 1, case let .branch(left, right) = a.content {
            if right.height > left.height, case let .branch(x, y) = right.content {
                return Piece(Piece(left, x), Piece(y, b))
            }
            return Piece(left, Piece(right, b))
        }
        if b.height > a.height + 1, case let .branch(left, right) = b.content {
            if left.height > right.height, case let .branch(x, y) = left.content {
                return Piece(Piece(a, x), Piece(y, right))
            }
            return Piece(Piece(a, left), right)
        }
        return Piece(a, b)
    }
}

// Pack small pastes and pages into 64 MiB anonymous files. The lock protects
// allocation and writes only. Readers use pread on immutable, published ranges.
// No global strong reference keeps a segment after the last snapshot releases it.
private final class CachePool: @unchecked Sendable {
    static let shared = CachePool()
    private let lock = NSLock()
    private weak var tail: CacheFile?
    private var used = 0

    func append(_ units: [UInt16]) throws -> (CacheFile, Int) {
        lock.lock()
        defer { lock.unlock() }
        let file: CacheFile
        if let tail, used + units.count <= 32 * 1_024 * 1_024 {
            file = tail
        } else {
            file = try CacheFile()
            tail = file
            used = 0
        }
        let start = used
        try file.write(start, units: units)
        used += units.count
        return (file, start)
    }
}

fileprivate final class CacheFile: Sendable {
    private let fd: Int32

    init() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SimpleTxt-XXXXXX")
        var path = Array(url.path.utf8CString)
        let descriptor = mkostemp(&path, O_CLOEXEC)
        guard descriptor >= 0 else { throw Self.failure(errno) }
        guard unlink(path) == 0 else {
            let error = Self.failure(errno)
            close(descriptor)
            throw error
        }
        fd = descriptor
    }

    deinit { close(fd) }

    private static func failure(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    func write(_ start: Int, units: [UInt16]) throws {
        try units.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let n = pwrite(fd, bytes.baseAddress! + offset, bytes.count - offset, off_t(start * 2 + offset))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw Self.failure(n < 0 ? errno : EIO) }
                offset += n
            }
        }
    }

    func read(_ start: Int, count: Int, to output: UnsafeMutableRawPointer) throws {
        var offset = 0
        while offset < count * 2 {
            let n = pread(fd, output + offset, count * 2 - offset, off_t(start * 2 + offset))
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw Self.failure(n < 0 ? errno : EIO) }
            offset += n
        }
    }
}
