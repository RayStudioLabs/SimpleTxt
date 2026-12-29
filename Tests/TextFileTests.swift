import Foundation
import CryptoKit

enum TextFileTests {
    private static let block = 64 * 1024
    private enum Failure: Error { case callback, check(String, Int) }

    private static func check(_ value: @autoclosure () throws -> Bool, _ message: String, _ line: Int = #line) throws {
        guard try value() else { throw Failure.check(message, line) }
    }

    private static func rejects(_ expected: DocumentError, _ operation: () throws -> Void, _ line: Int = #line) throws {
        do {
            try operation()
            throw Failure.check("Expected " + expected.messageKey, line)
        } catch let error as DocumentError where error.messageKey == expected.messageKey {}
    }

    private static func roundTrip(
        _ file: URL, _ encoding: TextEncoding, _ text: String, retries: Int = 0
    ) throws {
        let data = try encoding.encode(text)
        let expected = SHA256.hash(data: data).description
        let (decoded, detected) = try TextEncoding.decode(data)
        try check(decoded.utf8.elementsEqual(text.utf8) && encoding == detected, "In-memory \(encoding)")
        try data.write(to: file)
        var parts: [String] = []
        var attempts = 0
        let result = try TextEncoding.read(from: file, reset: {
            attempts += 1
            parts.removeAll()
        }) { part in
            try check(!part.isEmpty && part.utf16.count <= block, "Oversized read")
            parts.append(part)
        }
        try check(attempts == retries, "Unexpected retries for \(encoding)")
        try check(result.encoding == encoding && result.hash == expected, "Wrong format or SHA for \(encoding)")
        try check(parts.joined().utf8.elementsEqual(text.utf8), "Scalar changed in \(encoding)")
        let updated = try encoding.write(to: file, checking: result.hash) { append in
            for part in parts { try append(part) }
            try append("")
            try append("!")
        }
        let target = try encoding.encode(text + "!")
        try check(try Data(contentsOf: file) == target, "Changed bytes for \(encoding)")
        try check(try TextEncoding.hash(of: file) == updated, "Wrong output SHA")
        try check(updated == SHA256.hash(data: target).description, "Wrong incremental SHA")
    }

    private static func fixtures(_ file: URL) throws {
        let examples: [(TextEncoding, [UInt8], String)] = [
            (.utf8, [0xe4, 0xb8, 0xad], "中"),
            (.utf8BOM, [0xef, 0xbb, 0xbf, 0xe4, 0xb8, 0xad], "中"),
            (.utf16LE, [0xff, 0xfe, 0x2d, 0x4e], "中"),
            (.utf16BE, [0xfe, 0xff, 0x4e, 0x2d], "中"),
            (.utf32LE, [0xff, 0xfe, 0, 0, 0x2d, 0x4e, 0, 0], "中"),
            (.utf32BE, [0, 0, 0xfe, 0xff, 0, 0, 0x4e, 0x2d], "中"),
            (.gb18030, [0xd6, 0xd0, 0x81, 0x30, 0x81, 0x30], "中\u{80}"),
            (.windows1252, [0xff, 0x80], "ÿ€")
        ]
        for (format, bytes, expected) in examples {
            try Data(bytes).write(to: file)
            var content = ""
            let result = try TextEncoding.read(from: file, reset: { content = "" }) { content += $0 }
            try check(result.encoding == format && content == expected, "Fixture mismatch in \(format)")
            try check(try format.encode(content) == Data(bytes), "Wrong output bytes for \(format)")
        }
    }

    private static func boundaryCases(_ file: URL) throws {
        // The leading surrogate, each partial UTF-8/GB18030 scalar, and CRLF can cross reads.
        for gap in 0...3 {
            let prefix = String(repeating: "a", count: block - gap)
            let mixed = prefix + "😃中\r\n甲\r乙\n丙\u{2028}丁\u{2029}戊e\u{301}👩🏽‍💻"
            try roundTrip(file, .utf8, mixed)
            try roundTrip(file, .utf8BOM, mixed + "\0")
            try roundTrip(file, .gb18030, prefix + "😃中文甲\r\n乙", retries: 1)
            try roundTrip(file, .gb18030, prefix + "中文甲\r\n乙", retries: 1)
            try roundTrip(file, .windows1252, prefix + "ÿ€é\r\n", retries: 2)
        }
        let prefix = String(repeating: "a", count: block)
        try roundTrip(file, .utf8, prefix + "\u{feff}\u{feff}\u{fffd}")
        try roundTrip(file, .utf8BOM, "\u{feff}\u{feff}\0")
        try roundTrip(file, .utf8, prefix.dropLast() + "\r\n\r\r\n")
        for format in [TextEncoding.utf16LE, .utf16BE, .utf32LE, .utf32BE] {
            let width = format == .utf16LE || format == .utf16BE ? 2 : 4
            let text = String(repeating: "a", count: block / width - 1) + "🛠中🇨🇳\r\n\0\u{feff}"
            try roundTrip(file, format, text)
            try roundTrip(file, format, "")
        }
        try roundTrip(file, .utf8, "")
        try roundTrip(file, .utf8BOM, "")
        // Late fallback must discard all earlier chunks before retrying.
        try roundTrip(file, .windows1252, String(repeating: "a", count: block * 6) + "ÿ", retries: 2)
    }

    private static func randomized(_ file: URL) throws {
        var state: UInt32 = 0x54ab3412
        func draw(_ limit: Int) -> Int {
            state = 1664525 &* state &+ 1013904223
            return Int(state) % limit
        }
        let samples = ["\r", "\n", "\r\n", "🇩🇪", "文字", "💡", "🌝", "𠀃", "\u{feff}", "€", "a\u{308}", "ば"]
        for format in [TextEncoding.utf8, .utf8BOM, .utf16LE, .utf16BE, .utf32LE, .utf32BE, .gb18030] {
            var text = "甲"
            for _ in 0..<96 {
                text += String(repeating: "a", count: draw(5_000))
                text += samples[draw(samples.count)]
            }
            try roundTrip(file, format, text, retries: format == .gb18030 ? 1 : 0)
        }
    }

    private static func badInput(_ file: URL) throws {
        let invalid: [[UInt8]] = [
            [0, 65], [65, 0], [0xEF, 0xBB, 0xBF, 0xC2],
            [0xFF, 0xFE, 97], [0xFE, 0xFF, 0, 97, 0xD8, 0],
            [0xFF, 0xFE, 65, 0, 0, 0xDC], [0xFF, 0xFE, 0, 0, 65, 0, 0],
            [0, 0, 0xFE, 0xFF, 0, 0x11, 0, 0]
        ]
        for bytes in invalid {
            try Data(bytes).write(to: file)
            try rejects(.unsupportedEncoding) {
                _ = try TextEncoding.read(from: file, reset: {}) { _ in }
            }
            try rejects(.unsupportedEncoding) { _ = try TextEncoding.decode(Data(bytes)) }
        }
        try (Data(repeating: 65, count: block * 2) + Data([0xff])).write(to: file)
        try rejects(.unsupportedEncoding) {
            _ = try TextEncoding.read(from: file, reset: { throw Failure.callback }) { _ in
                throw DocumentError.unsupportedEncoding
            }
        }
        do {
            _ = try TextEncoding.read(from: file, reset: { throw Failure.callback }) { _ in }
            throw Failure.check("Reset error ignored", #line)
        } catch Failure.callback {}
        try Data(repeating: 65, count: block * 2).write(to: file)
        try rejects(.changedOnDisk) {
            _ = try TextEncoding.read(from: file, reset: {}) { _ in
                try Data("replaced during read".utf8).write(to: file, options: .atomic)
            }
        }
    }

    private static func atomicWrite(_ file: URL) throws {
        let manager = FileManager.default
        let original = "首\r\n尾"
        let first = try TextEncoding.utf8.write(to: file, checking: nil) { try $0(original) }
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try rejects(.unrepresentableText) {
            _ = try TextEncoding.windows1252.write(to: file, checking: first) { append in
                try append("a")
                try append("不")
            }
        }
        try check(try TextEncoding.hash(of: file) == first, "Encoding error overwrote original")
        do {
            _ = try TextEncoding.utf8.write(to: file, checking: first) { append in
                try append("new")
                throw Failure.callback
            }
            throw Failure.check("Write ignored callback error", #line)
        } catch Failure.callback {}
        try check(try TextEncoding.hash(of: file) == first, "Producer error overwrote original")
        let next = try TextEncoding.utf8.write(to: file, checking: first) { append in
            try append(String(repeating: "🔥👏你\u{feff}", count: block))
        }
        let permissions = try manager.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        try check(permissions?.intValue == 0o600, "Original permissions were lost")
        try check(try TextEncoding.hash(of: file) == next, "Oversized append failed")
        let huge = String(repeating: "🔥👏你\u{feff}", count: block)
        try check(try Data(contentsOf: file) == Data(huge.utf8), "Oversized append cut through scalar")
        let same = try TextEncoding.utf8.write(to: file, checking: first) { try $0(huge) }
        try check(same == next, "Already applied write rejected")
        try rejects(.changedOnDisk) {
            _ = try TextEncoding.utf8.write(to: file, checking: first) { try $0("different") }
        }
        let external = Data("other process".utf8)
        try rejects(.changedOnDisk) {
            _ = try TextEncoding.utf8.write(to: file, checking: next) { append in
                try append("older version")
                try external.write(to: file, options: .atomic)
            }
        }
        try check(try Data(contentsOf: file) == external, "External change was overwritten")
        try rejects(.changedOnDisk) {
            _ = try TextEncoding.utf8.write(to: file, checking: next) { append in
                try append("in progress")
                try manager.removeItem(at: file)
            }
        }
        try rejects(.changedOnDisk) {
            _ = try TextEncoding.utf8.write(to: file, checking: next) { try $0("recreated") }
        }
        try check(!manager.fileExists(atPath: file.path), "Deleted file was recreated")
        for _ in 0..<2 {
            try rejects(.changedOnDisk) {
                _ = try TextEncoding.utf8.write(to: file, checking: nil) { append in
                    try append("Save As")
                    try external.write(to: file, options: .atomic)
                }
            }
            try check(try Data(contentsOf: file) == external, "Concurrent creation or replacement lost")
        }
        try manager.removeItem(at: file)
        try manager.createDirectory(at: file, withIntermediateDirectories: false)
        try rejects(.changedOnDisk) {
            _ = try TextEncoding.utf8.write(to: file, checking: nil) { try $0("wrong type") }
        }
        try manager.removeItem(at: file)
    }

    private static func stress(_ file: URL) throws {
        let text = String(repeating: "a中👩\r\n", count: 6553) + "尾!"
        let digest = try TextEncoding.utf8.write(to: file, checking: nil) { append in
            for _ in 0..<2048 { try append(text) }
        }
        var units = 0
        let result = try TextEncoding.read(from: file, reset: { throw Failure.callback }) { part in
            try check(part.utf16.count <= block, "Oversized stress read")
            units += part.utf16.count
        }
        try check(units == text.utf16.count * 2048 && result.hash == digest, "Stress fixture mismatch")
        try check(try TextEncoding.hash(of: file) == digest, "Stress hash mismatch")
        print("Read + wrote + hashed \(text.utf8.count * 2048) bytes")
    }

    static func main() throws {
        let manager = FileManager.default
        let folder = URL(fileURLWithPath: "build", isDirectory: true)
            .appendingPathComponent("TextFileTests-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }
        let file = folder.appendingPathComponent("sample.txt")
        if CommandLine.arguments.contains("--stress") {
            try stress(file)
        } else {
            try fixtures(file)
            try boundaryCases(file)
            try randomized(file)
            try badInput(file)
            try atomicWrite(file)
            try check(try manager.contentsOfDirectory(atPath: folder.path).isEmpty, "Staging leak")
        }
        print("TextFileTests passed")
    }
}
