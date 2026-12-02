import AppKit
import CoreFoundation
import CryptoKit

enum DocumentError: Error {
    case unsupportedEncoding
    case unrepresentableText
    case changedOnDisk
    case alreadyOpen

    var messageKey: String {
        switch self {
        case .unsupportedEncoding: "unsupportedEncoding"
        case .unrepresentableText: "unrepresentableText"
        case .changedOnDisk: "changedOnDisk"
        case .alreadyOpen: "alreadyOpen"
        }
    }
}

enum TextEncoding: String, Codable {
    case utf8, utf8BOM, utf16LE, utf16BE, utf32LE, utf32BE, gb18030, windows1252

    private var format: String.Encoding {
        switch self {
        case .utf8, .utf8BOM: .utf8
        case .utf16LE: .utf16LittleEndian
        case .utf16BE: .utf16BigEndian
        case .utf32LE: .utf32LittleEndian
        case .utf32BE: .utf32BigEndian
        case .gb18030:
            String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            ))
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

    static func decode(_ data: Data) throws -> (String, TextEncoding) {
        let marked: [TextEncoding] = [.utf32LE, .utf32BE, .utf8BOM, .utf16LE, .utf16BE]
        if let encoding = marked.first(where: { data.starts(with: $0.marker) }) {
            guard let text = String(data: data.dropFirst(encoding.marker.count), encoding: encoding.format) else {
                throw DocumentError.unsupportedEncoding
            }
            return (text, encoding)
        }

        guard !data.contains(0) else { throw DocumentError.unsupportedEncoding }
        for encoding in [TextEncoding.utf8, .gb18030, .windows1252] {
            if let text = String(data: data, encoding: encoding.format) {
                return (text, encoding)
            }
        }
        throw DocumentError.unsupportedEncoding
    }

    func encode(_ text: String) throws -> Data {
        guard let content = text.data(using: format, allowLossyConversion: false) else {
            throw DocumentError.unrepresentableText
        }
        return marker + content
    }
}

final class TextDocument: Codable {
    // Keep the existing draft name in the workspace file and localize it only for display.
    private static let draftNamePrefix = "未命名"
    private static let draftNameSuffix = ".txt"
    let id: UUID
    private(set) var name: String
    private(set) var fileURL: URL?
    private var encoding: TextEncoding = .utf8
    private var diskHash: String?
    private(set) var needsFileSave = false
    private(set) var text = ""

    enum CodingKeys: String, CodingKey {
        case id, name, fileURL, encoding, diskHash, needsFileSave, text
    }

    init(untitledNumber: Int) {
        id = UUID()
        name = Self.draftNamePrefix + String(untitledNumber) + Self.draftNameSuffix
    }

    init(fileURL: URL) throws {
        id = UUID()
        let url = fileURL.standardizedFileURL.resolvingSymlinksInPath()
        name = url.lastPathComponent
        self.fileURL = url
        try reload()
    }

    func displayName(in language: InterfaceLanguage) -> String {
        guard fileURL == nil, name.hasPrefix(Self.draftNamePrefix), name.hasSuffix(Self.draftNameSuffix),
              let number = Int(name.dropFirst(Self.draftNamePrefix.count).dropLast(Self.draftNameSuffix.count))
        else { return name }
        return language.text("untitled", String(number))
    }

    func edit(_ value: String) {
        guard value != text else { return }
        text = value
        needsFileSave = fileURL != nil
    }

    func reload() throws {
        guard let fileURL, !needsFileSave else { return }
        let data = try Data(contentsOf: fileURL)
        (text, encoding) = try TextEncoding.decode(data)
        diskHash = Self.hash(data)
    }

    func refersTo(_ url: URL) -> Bool {
        guard let fileURL else { return false }
        if fileURL == url.standardizedFileURL.resolvingSymlinksInPath() { return true }
        let key: Set<URLResourceKey> = [.fileResourceIdentifierKey]
        guard
            let current = try? fileURL.resourceValues(forKeys: key).fileResourceIdentifier as? NSObject,
            let proposed = try? url.resourceValues(forKeys: key).fileResourceIdentifier as? NSObject
        else { return false }
        return current == proposed
    }

    func writeToCurrentFile() throws {
        guard let fileURL, needsFileSave else { return }
        let data = try encoding.encode(text)
        let current: Data
        do {
            current = try Data(contentsOf: fileURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            throw DocumentError.changedOnDisk
        }
        if current != data {
            guard Self.hash(current) == diskHash else { throw DocumentError.changedOnDisk }
            try data.write(to: fileURL, options: .atomic)
        }
        diskHash = Self.hash(data)
        needsFileSave = false
    }

    func save(to url: URL) throws {
        let destination = url.standardizedFileURL.resolvingSymlinksInPath()
        if refersTo(destination) {
            try writeToCurrentFile()
            return
        }
        let data = try TextEncoding.utf8.encode(text)
        try data.write(to: destination, options: .atomic)
        fileURL = destination
        name = destination.lastPathComponent
        encoding = .utf8
        diskHash = Self.hash(data)
        needsFileSave = false
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).description
    }
}

final class WindowSession: Codable {
    let id: UUID
    var tabs: [TextDocument]
    var selectedID: UUID
    var frame: String?

    init(document: TextDocument, frame: NSRect? = nil) {
        id = UUID()
        tabs = [document]
        selectedID = document.id
        self.frame = frame.map(NSStringFromRect)
    }

    var selection: TextDocument? {
        tabs.first { $0.id == selectedID } ?? tabs.first
    }

    func remove(_ document: TextDocument) {
        guard let index = tabs.firstIndex(where: { $0.id == document.id }) else { return }
        tabs.remove(at: index)
        if selectedID == document.id, !tabs.isEmpty {
            selectedID = tabs[min(index, tabs.count - 1)].id
        }
    }
}

struct WorkspaceState: Codable {
    var nextUntitled = 1
    var windows: [WindowSession] = []
    var closedTabs: [TextDocument] = []
    var activeWindowID: UUID?

    mutating func newDocument() -> TextDocument {
        let document = TextDocument(untitledNumber: nextUntitled)
        nextUntitled += 1
        return document
    }
}

struct WorkspaceStore {
    let file: URL

    init(file: URL? = nil) {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.file = file ?? support.appendingPathComponent("SimpleTxt", isDirectory: true)
            .appendingPathComponent("Workspace.json")
    }

    func load() throws -> WorkspaceState {
        do {
            return try JSONDecoder().decode(WorkspaceState.self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return WorkspaceState()
        }
    }

    func save(_ state: WorkspaceState) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: file, options: .atomic)
    }

    func preserveUnreadableFile() throws -> URL {
        let copy = file.deletingLastPathComponent()
            .appendingPathComponent("Workspace-\(UUID().uuidString).json")
        try FileManager.default.copyItem(at: file, to: copy)
        return copy
    }
}
