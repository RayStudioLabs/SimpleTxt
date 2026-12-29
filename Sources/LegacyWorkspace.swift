import Foundation

// 1.0 stored all text inline. Leave JSON syntax, escapes and schema validation
// to JSONDecoder, but replace very large text values with temporary keys before
// decoding the manifest. No recovery file is published until the next save.
struct LegacyWorkspace {
    static let blockSize = 65_536

    private var metadata = Data()
    private var values: [String: TextSnapshot] = [:]
    private var quoted = false
    private var escaped = false
    private var inText = false
    private var literal = Data()
    private var builder: TextBuilder?

    static func read(_ url: URL) throws -> (WorkspaceState, [String: TextSnapshot]) {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var input = Self()
        while try autoreleasepool(invoking: { () throws -> Bool in
            guard let data = try file.read(upToCount: blockSize), !data.isEmpty else { return false }
            try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                for byte in bytes { try input.consume(byte) }
            }
            return true
        }) {}
        guard !input.quoted else { throw CocoaError(.fileReadCorruptFile) }
        return (try JSONDecoder().decode(WorkspaceState.self, from: input.metadata), input.values)
    }

    private var afterTextKey: Bool {
        var i = metadata.count
        func skipWhitespace() {
            while i > 0 && [9, 10, 13, 32].contains(metadata[i - 1]) { i -= 1 }
        }
        skipWhitespace()
        guard i > 0 && metadata[i - 1] == 58 else { return false }
        i -= 1
        skipWhitespace()
        return i >= 6 && metadata[(i - 6)..<i].elementsEqual("\"text\"".utf8)
    }

    private mutating func consume(_ byte: UInt8) throws {
        let quote: UInt8 = 0x22
        if !quoted {
            if byte == quote {
                quoted = true
                inText = afterTextKey
            }
            if inText { literal.append(quote) } else { metadata.append(byte) }
            return
        }
        if !escaped && byte == quote {
            if inText {
                literal.append(quote)
                if let builder {
                    try builder.append(JSONDecoder().decode(String.self, from: literal))
                    let key = UUID().uuidString
                    values[key] = try builder.finish()
                    metadata.append(contentsOf: "\"\(key)\"".utf8)
                    self.builder = nil
                } else {
                    metadata.append(literal)
                }
                literal.removeAll(keepingCapacity: true)
            } else { metadata.append(byte) }
            quoted = false
            inText = false
            return
        }
        if inText {
            if literal.count >= Self.blockSize && !escaped && byte & 0xc0 != 0x80 {
                // A JSON escape can straddle a block, including a pair of
                // \uXXXX escapes. Retry after the next complete scalar.
                var token = literal
                token.append(quote)
                if let text = try? JSONDecoder().decode(String.self, from: token) {
                    if builder == nil { builder = TextBuilder() }
                    try builder?.append(text)
                    literal.removeAll(keepingCapacity: true)
                    literal.append(quote)
                } else if literal.count > Self.blockSize + 12 {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
            literal.append(byte)
        } else { metadata.append(byte) }
        escaped = !escaped && byte == 0x5c
    }
}
