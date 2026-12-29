import Foundation
import CoreFoundation
import CryptoKit

// The user's approval applies to the file they selected, including the case
// where it did not exist yet. Capture it before any pending edit or save waits.
struct SaveDestination {
    let url: URL
    let version: TextEncoding.Version?

    init(_ url: URL) throws {
        self.url = url.standardizedFileURL.resolvingSymlinksInPath()
        version = try TextEncoding.Version.current(self.url)
    }
}

enum TextEncoding: String, Codable {
    case utf8, utf8BOM, utf16LE, utf16BE, utf32LE, utf32BE, gb18030, windows1252

    private static let gbEncoding = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)

    private var format: String.Encoding {
        switch self {
        case .utf8, .utf8BOM: .utf8
        case .utf16LE: .utf16LittleEndian
        case .utf16BE: .utf16BigEndian
        case .utf32LE: .utf32LittleEndian
        case .utf32BE: .utf32BigEndian
        case .gb18030:
            String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(Self.gbEncoding))
        case .windows1252: .windowsCP1252
        }
    }

    private var marker: Data {
        switch self {
        case .utf8BOM: Data([0xEF, 0xBB, 0xBF])
        case .utf16LE: Data([0xFF, 0xFE])
        case .utf16BE: Data([0xFE, 0xFF])
        case .utf32LE: Data([0xFF, 0xFE, 0x00, 0x00])
        case .utf32BE: Data([0x00, 0x00, 0xFE, 0xFF])
        default: Data()
        }
    }

    private static let blockSize = 64 * 1024

    private static func candidates(for data: Data) -> [TextEncoding] {
        // UTF-32LE shares its first two bytes with UTF-16LE.
        let marked: [TextEncoding] = [.utf32LE, .utf32BE, .utf8BOM, .utf16LE, .utf16BE]
        if let encoding = marked.first(where: { data.starts(with: $0.marker) }) {
            return [encoding]
        }
        return [.utf8, .gb18030, .windows1252]
    }

    private func decodeContent(_ data: Data) -> String? {
        switch self {
        case .utf8, .utf8BOM:
            // String(data:encoding:) silently removes U+FEFF at the start of every block.
            let text = String(decoding: data, as: UTF8.self)
            return Data(text.utf8) == data ? text : nil
        case .utf16LE, .utf16BE:
            guard data.count.isMultiple(of: 2) else { return nil }
        case .utf32LE, .utf32BE:
            guard data.count.isMultiple(of: 4) else { return nil }
        case .gb18030, .windows1252:
            break
        }
        return String(data: data, encoding: format)
    }

    private static func hasNull(_ data: Data) -> Bool {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in bytes.contains(0) }
    }

    static func decode(_ data: Data) throws -> (String, TextEncoding) {
        for encoding in candidates(for: data) {
            guard !encoding.marker.isEmpty || !hasNull(data) else { break }
            if let text = encoding.decodeContent(data.dropFirst(encoding.marker.count)) {
                return (text, encoding)
            }
        }
        throw DocumentError.unsupportedEncoding
    }

    private func encodeContent(_ text: String) throws -> Data {
        if text.isEmpty { return Data() }
        let data: Data
        if self == .gb18030 {
            // At most four bytes per unit. Reserve that bound so each block needs one pass.
            let source = text as CFString
            let length = CFStringGetLength(source)
            var bytes = [UInt8](repeating: 0, count: 4 * length)
            var used = 0
            let converted = CFStringGetBytes(source, CFRange(location: 0, length: length),
                                             Self.gbEncoding, 0, false, &bytes, 4 * length, &used)
            guard converted == length else { throw DocumentError.unrepresentableText }
            data = Data(bytes.prefix(used))
        } else if let encoded = text.data(using: format, allowLossyConversion: false) {
            data = encoded
        } else {
            throw DocumentError.unrepresentableText
        }
        // Legacy encoders can silently normalize or discard scalars even in lossless mode.
        if self == .gb18030 || self == .windows1252 {
            guard let roundTrip = decodeContent(data), Data(roundTrip.utf8) == Data(text.utf8) else {
                throw DocumentError.unrepresentableText
            }
        }
        return data
    }

    func encode(_ text: String) throws -> Data {
        try marker + encodeContent(text)
    }

    /// Only a decoder rejection returns nil. Errors from the caller's cache or from I/O
    /// must propagate immediately, even if the error itself is unsupportedEncoding.
    private func stream(_ file: FileHandle, append: (String) throws -> Void) throws -> String? {
        let bom = marker
        try file.seek(toOffset: UInt64(bom.count))
        var hash = SHA256()
        hash.update(data: bom)
        var carry = Data()
        while let block = try autoreleasepool(invoking: { try file.read(upToCount: Self.blockSize - carry.count) }),
              !block.isEmpty {
            let tail = try autoreleasepool { () throws -> Data? in
                guard !bom.isEmpty || !Self.hasNull(block) else { throw DocumentError.unsupportedEncoding }
                hash.update(data: block)
                let data = carry.isEmpty ? block : carry + block
                // A partial scalar takes at most three trailing bytes in all supported formats.
                // Accept the longest valid prefix so GB18030 lead/trail ambiguity is resolved
                // from the previous known boundary, including its four-byte sequences.
                for n in 0...min(3, data.count) {
                    if let text = decodeContent(data.dropLast(n)) {
                        if !text.isEmpty { try append(text) }
                        return Data(data.suffix(n))
                    }
                }
                return nil
            }
            guard let tail else { return nil }
            carry = tail
        }
        guard carry.isEmpty else { return nil }
        return hash.finalize().description
    }

    static func read(
        from url: URL, reset: () throws -> Void, append: (String) throws -> Void
    ) throws -> (encoding: TextEncoding, hash: String) {
        let initial = try Version(of: url)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var header = Data()
        while header.count < 4, let part = try file.read(upToCount: 4 - header.count), !part.isEmpty {
            header.append(part)
        }
        for (attempt, encoding) in candidates(for: header).enumerated() {
            if attempt > 0 { try reset() }
            if let digest = try encoding.stream(file, append: append) {
                guard try Version(of: url) == initial else { throw DocumentError.changedOnDisk }
                return (encoding, digest)
            }
        }
        throw DocumentError.unsupportedEncoding
    }

    static func hash(of url: URL) throws -> String {
        let initial = try Version(of: url)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var digest = SHA256()
        while let data = try autoreleasepool(invoking: { try file.read(upToCount: blockSize) }), !data.isEmpty {
            digest.update(data: data)
        }
        guard try Version(of: url) == initial else { throw DocumentError.changedOnDisk }
        return digest.finalize().description
    }

    /// Detect a concurrent replacement or in-place change during a long read or conflict check.
    struct Version: Equatable, Codable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let modified, modifiedNS, changed, changedNS: Int

        init(of url: URL) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT { throw CocoaError(.fileReadNoSuchFile) }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard info.st_mode & S_IFMT == S_IFREG else {
                throw DocumentError.changedOnDisk
            }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            modified = info.st_mtimespec.tv_sec
            modifiedNS = info.st_mtimespec.tv_nsec
            changed = info.st_ctimespec.tv_sec
            changedNS = info.st_ctimespec.tv_nsec
        }

        static func current(_ url: URL) throws -> Self? {
            do { return try Version(of: url) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        }
    }

    private func writeContent(
        to file: FileHandle, produce: (_ append: (String) throws -> Void) throws -> Void
    ) throws -> String {
        var hash = SHA256()
        func put(_ bytes: Data) throws {
            try file.write(contentsOf: bytes)
            hash.update(data: bytes)
        }
        if !marker.isEmpty { try put(marker) }
        try produce { text in
            let bytes = text.utf8
            var start = bytes.startIndex
            while start < bytes.endIndex {
                var end = bytes.index(start, offsetBy: Self.blockSize, limitedBy: bytes.endIndex) ?? bytes.endIndex
                while end < bytes.endIndex && bytes[end] & 0xc0 == 0x80 {
                    end = bytes.index(before: end)
                }
                try autoreleasepool {
                    let part = start == bytes.startIndex && end == bytes.endIndex
                        ? text : String(decoding: bytes[start..<end], as: UTF8.self)
                    try put(encodeContent(part))
                }
                start = end
            }
        }
        try file.synchronize()
        return hash.finalize().description
    }

    /// Stage on the destination volume, verify the *current* file after production, then
    /// replace atomically with the original metadata.
    func write(
        to url: URL, checking expectedHash: String?, authorized target: SaveDestination? = nil,
        produce: (_ append: (String) throws -> Void) throws -> Void
    ) throws -> String {
        let manager = FileManager.default
        let original = try Version.current(url)
        if let target, target.url != url || original != target.version {
            throw DocumentError.changedOnDisk
        }
        if expectedHash != nil && original == nil {
            throw DocumentError.changedOnDisk
        }
        let folder = url.deletingLastPathComponent()
            .appendingPathComponent(".SimpleTxt-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: folder) }
        let staged = folder.appendingPathComponent("Contents")
        try Data().write(to: staged, options: .withoutOverwriting)
        let file = try FileHandle(forWritingTo: staged)
        let digest: String
        do {
            digest = try writeContent(to: file, produce: produce)
        } catch {
            try? file.close()
            throw error
        }
        try file.close()
        if let expectedHash {
            let current: String
            do {
                current = try Self.hash(of: url)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                throw DocumentError.changedOnDisk
            }
            if current == digest { return digest }
            guard current == expectedHash else { throw DocumentError.changedOnDisk }
        } else {
            // Save As authorizes replacement of the selected destination,
            // not a file another process created or modified while staging.
            guard try Version.current(url) == original else { throw DocumentError.changedOnDisk }
            if original == nil {
                try manager.moveItem(at: staged, to: url)
                return digest
            }
        }
        _ = try manager.replaceItemAt(url, withItemAt: staged)
        return digest
    }
}
