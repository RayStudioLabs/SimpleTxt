import Foundation

struct TextSnapshotTests {
    static func main() throws {
        if CommandLine.arguments.contains("--stress") {
            try stress()
            return
        }
        if CommandLine.arguments.contains("--limited-file") {
            try limitedFile()
            return
        }
        try boundaries()
        try sharedCopies()
        try randomEdits()
        try typing()
        try manyLines()
        try concurrentReaders()
        print("TextSnapshotTests passed")
    }

    static func check(_ condition: @autoclosure () throws -> Bool, line: UInt = #line) rethrows {
        if try !condition() { fatalError("TextSnapshotTests failed on line \(line)") }
    }

    static func rejected(_ body: () throws -> Void, line: UInt = #line) {
        do {
            try body()
            fatalError("Expected an error on line \(line)")
        } catch { }
    }

    // Independent, direct reference implementation on an array of UTF-16 units.
    struct Reference {
        let units: [UInt16]
        var starts = [0]

        init(_ units: [UInt16]) {
            self.units = units
            var i = 0
            while i < units.count {
                let c = units[i]
                i += 1
                guard [10, 13, 0x85, 0x2028, 0x2029].contains(c) else { continue }
                if c == 13, i < units.count, units[i] == 10 { i += 1 }
                starts.append(i)
            }
        }

        func verify(_ snapshot: TextSnapshot) throws {
            check(snapshot.length == units.count)
            check(snapshot.lineCount == starts.count)
            try check(snapshot.offset(ofLine: starts.count) == units.count)
            let span = NSRange(location: 0, length: units.count)
            try check(snapshot.read(span).utf16.elementsEqual(units))
            var stream = [UInt16]()
            try snapshot.forEachChunk {
                check((1...65_536).contains($0.utf16.count))
                stream.append(contentsOf: $0.utf16)
            }
            check(stream == units)

            for i in stride(from: 0, to: starts.count, by: max(1, starts.count / 29)) {
                try check(snapshot.offset(ofLine: i) == starts[i])
            }
            let positions = Array(stride(from: 0, through: units.count, by: max(1, units.count / 37))) + [units.count]
            for i in positions {
                let expected = starts.lastIndex { $0 <= i }!
                try check(snapshot.line(at: i) == expected)
                let inside = i > 0 && i < units.count &&
                    ((0xDC00...0xDFFF).contains(units[i]) || (units[i - 1] == 13 && units[i] == 10))
                try check(snapshot.boundary(at: i) == (inside ? i - 1 : i))
                try check(snapshot.boundary(at: i, forward: true) == (inside ? i + 1 : i))
            }
            for width in [0, 7, 96, Int.max] {
                let strideWidth = max(1, width)
                let last = starts.count - 1 + units.count / strideWidth
                var i = 0, line = 0
                for row in stride(from: -1, through: last + 1, by: max(1, last / 37)) {
                    while i < units.count && line + i / strideWidth < row {
                        i += 1
                        if line + 1 < starts.count, starts[line + 1] == i { line += 1 }
                    }
                    try check(snapshot.offset(nearRow: row, columns: width) == i)
                }
                try check(snapshot.offset(nearRow: Int.max, columns: width) == units.count)
            }
        }
    }

    static func boundaries() throws {
        let builder = TextBuilder()
        try Reference([]).verify(.empty)
        let unicode = "a\r\n😀e\u{301}中\u{85}x\u{2028}y\u{2029}\r\u{FEFF}\u{0}\n"
        let small = try TextSnapshot(unicode as NSString)
        try Reference(Array(unicode.utf16)).verify(small)
        try check(small.boundary(at: 2) == 1 && small.boundary(at: 4, forward: true) == 5)
        try check(small.slice(NSRange(location: 2, length: 1)).lineCount == 2)
        for range in [NSRange(location: NSNotFound, length: 1), NSRange(location: -1, length: 1),
                      NSRange(location: 0, length: -1), NSRange(location: 4, length: 0),
                      NSRange(location: 3, length: 1), NSRange(location: 4, length: 1),
                      NSRange(location: 1, length: Int.max)] {
            rejected { _ = try small.read(range) }
            rejected { _ = try small.slice(range) }
            rejected { _ = try small.replacing(range, with: .empty) }
            rejected { try small.forEachChunk(in: range) { _ in fatalError() } }
        }
        rejected { _ = try small.line(at: -1) }
        rejected { _ = try small.boundary(at: small.length + 1) }
        rejected { _ = try small.offset(ofLine: small.lineCount + 1) }

        // The CRLF spans physical pages. A surrogate pair spans the first
        // 65,536-unit transfer window. The interior BOM must survive both.
        var value = String(repeating: "a", count: 16_383) + "\r"
        try builder.append(value)
        let more = "\n" + String(repeating: "b", count: 65_535 - 16_385) + "🐯\u{FEFF}"
        try builder.append(more)
        value += more
        var previous = try builder.finish()
        try Reference(Array(value.utf16)).verify(previous)
        try check(previous.offset(ofLine: 1) == 16_385)
        try check(previous.line(at: 16_384) == 0)
        try check(previous.offset(nearRow: 1, columns: Int.max) == 16_385)
        try check(previous.offset(nearRow: 1, columns: 16_384) == 16_384)
        try check(previous.offset(nearRow: 2, columns: 16_385) == 16_385)
        var lengths = [Int]()
        try previous.forEachChunk { lengths.append($0.utf16.count) }
        check(lengths == [65_535, 3])
        var selected = ""
        try previous.forEachChunk(in: NSRange(location: 16_382, length: 5)) { selected += $0 }
        check(selected == "a\r\nbb")

        let span = NSRange(location: 16_384, length: 0)
        let modified = try previous.replacing(span, with: small)
        check(modified.lineCount == previous.lineCount + small.lineCount)
        let revert = try modified.replacing(NSRange(location: span.location, length: small.length), with: .empty)
        try Reference(Array(value.utf16)).verify(revert)
        try builder.append(unicode)
        let next = try builder.finish()
        try Reference(Array((value + unicode).utf16)).verify(next)
        try Reference(Array(value.utf16)).verify(previous)
        previous = try next.slice(NSRange(location: 0, length: value.utf16.count))
        var delivered = 0
        rejected {
            try previous.forEachChunk { _ in
                delivered += 1
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        check(delivered == 1)
    }

    static func sharedCopies() throws {
        var text = try TextSnapshot("\n")
        for _ in 0..<61 {
            text = try text.replacing(NSRange(location: text.length, length: 0), with: text)
        }
        check(text.length == 1 << 61 && text.lineCount == text.length + 1)
        try check(text.offset(nearRow: 1 << 62, columns: 1) == text.length)
        try check(text.offset(ofLine: text.length - 1) == text.length - 1)
        rejected { _ = try text.replacing(NSRange(location: 0, length: 0), with: text) }
    }

    static func randomEdits() throws {
        var seed: UInt64 = 0x196608
        func random(_ limit: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return Int((seed >> 17) % UInt64(limit))
        }
        let initial = String(repeating: "0123456789\r\n你好𐐷🍌e\u{301}", count: 7_000)
        let original = try TextSnapshot(initial as NSString)
        var units = Array(initial.utf16)
        var snapshot = original
        let values = ["", "🇧🇷", "a", "\r", "\n", "\r\n", "漢字", "\u{2029}", "e\u{301}", "👨‍👩‍👧‍👦"]
        func safe(_ i: Int) -> Int {
            i < units.count && (0xDC00...0xDFFF).contains(units[i]) ? i - 1 : i
        }
        for n in 0..<1_200 {
            let position = safe(random(units.count + 1))
            let end = safe(min(units.count, position + random(55)))
            let range = NSRange(location: position, length: end - position)
            let fragment: TextSnapshot
            let inserted: [UInt16]
            if n % 17 == 0 {
                let start = safe(random(units.count + 1))
                let stop = safe(min(units.count, start + random(720)))
                fragment = try snapshot.slice(NSRange(location: start, length: stop - start))
                inserted = Array(units[start..<stop])
            } else {
                let value = values[random(values.count)]
                fragment = try TextSnapshot(value as NSString)
                inserted = Array(value.utf16)
            }
            snapshot = try snapshot.replacing(range, with: fragment)
            units.replaceSubrange(position..<end, with: inserted)
            if n % 73 == 0 { try Reference(units).verify(snapshot) }
        }
        try Reference(units).verify(snapshot)
        try Reference(Array(initial.utf16)).verify(original)
    }

    static func typing() throws {
        let first = try TextSnapshot("abcdef")
        let key = try TextSnapshot("あ")
        var current = first
        for i in 0..<20_000 {
            current = try current.replacing(NSRange(location: 3 + i, length: 0), with: key)
        }
        try Reference(Array(("abc" + String(repeating: "あ", count: 20_000) + "def").utf16)).verify(current)
        try check(first.read(NSRange(location: 0, length: 6)) == "abcdef")
    }

    static func manyLines() throws {
        let builder = TextBuilder()
        for i in 0..<100_000 { try builder.append("第\(i)行🌏\r\n") }
        let text = try builder.finish()
        check(text.lineCount == 100_001)
        for i in [0, 1, 9_999, 50_000, 90_000, 99_999] {
            let start = try text.offset(ofLine: i), end = try text.offset(ofLine: i + 1)
            try check(text.line(at: start) == i)
            try check(text.read(NSRange(location: start, length: end - start)) == "第\(i)行🌏\r\n")
        }
        try check(text.offset(ofLine: 100_000) == text.length)
    }

    static func concurrentReaders() throws {
        let base = try TextSnapshot(String(repeating: "123456789\n", count: 120_000) as NSString)
        DispatchQueue.concurrentPerform(iterations: 100) { i in
            do {
                let n = 11_500 * i
                let expected = String(repeating: "中\(i)🚵", count: 2_048)
                let replacement = try TextSnapshot(expected as NSString)
                let modified = try base.replacing(NSRange(location: n, length: 10), with: replacement)
                try check(modified.read(NSRange(location: n, length: replacement.length)) == expected)
                try check(base.read(NSRange(location: n, length: 10)) == "123456789\n")
            } catch { fatalError("\(error)") }
        }
    }

    // Run in a child process under a 16 KiB file limit:
    // /bin/bash -c 'trap "" XFSZ; ulimit -f 16; exec build/long-document/SimpleTxtTests snapshot --limited-file'
    static func limitedFile() throws {
        let value = String(repeating: "abc", count: 1_024)
        let original = try TextSnapshot(value as NSString)
        let builder = TextBuilder()
        try builder.append("start")
        do {
            try builder.append(String(repeating: "大🐯", count: 20_000))
            fatalError("Missing the file limit")
        } catch let error as POSIXError where error.code == .EFBIG {
            rejected { _ = try builder.finish() }
            rejected { try builder.append("more") }
        }
        let next = try TextSnapshot(String(repeating: "中", count: 2_048) as NSString)
        try check(next.read(NSRange(location: 0, length: next.length)) == String(repeating: "中", count: 2_048))
        try check(original.read(NSRange(location: 0, length: original.length)) == value)
        print("Cache write failure preserved existing and subsequent snapshots")
    }

    // Optional peak-RSS check, generating a 128 MiB UTF-16 line incrementally.
    static func stress() throws {
        let builder = TextBuilder()
        let chunk = String(repeating: "a中🚵", count: 4_096)
        for _ in 0..<4_096 { try builder.append(chunk) }
        let text = try builder.finish()
        check(text.length == 67_108_864 && text.lineCount == 1)
        let mid = try text.offset(nearRow: 524_288, columns: 64)
        check(mid == 33_554_432)
        let edit = try text.replacing(NSRange(location: mid, length: 4), with: TextSnapshot("中\r\n🚵"))
        try check(edit.offset(ofLine: 1) == mid + 3)
        var count = 0
        try edit.forEachChunk { count += $0.utf16.count }
        check(count == text.length + 1)
        print("Streamed \(count) UTF-16 units")
    }
}
