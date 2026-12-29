import AppKit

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

// Only metadata and small drafts belong in the workspace manifest. Large bodies
// are immutable until the next manifest has been committed successfully.
private struct BodyReference: Codable {
    let id: UUID
    let hash: String
}

final class TextDocument: Codable {
    private static let draftNamePrefix = "未命名"
    private static let draftNameSuffix = ".txt"
    private static let inlineLimit = 4096

    let id: UUID
    private(set) var name: String
    private(set) var fileURL: URL?
    private var encoding: TextEncoding = .utf8
    private var diskHash: String?
    private(set) var needsFileSave = false
    private var text: String?
    private var body: BodyReference?
    private(set) var snapshot: TextSnapshot?
    private(set) var revision: UInt64 = 0

    enum CodingKeys: String, CodingKey {
        case id, name, fileURL, encoding, diskHash, needsFileSave, text, body
    }

    init(untitledNumber: Int) {
        id = UUID()
        name = Self.draftNamePrefix + String(untitledNumber) + Self.draftNameSuffix
        snapshot = .empty
        text = ""
    }

    init(fileURL: URL) throws {
        id = UUID()
        let url = fileURL.standardizedFileURL.resolvingSymlinksInPath()
        name = url.lastPathComponent
        self.fileURL = url
        try reload()
    }

    // Each background operation owns its own metadata. TextSnapshot shares
    // immutable pieces, so a checkpoint does not copy the text or its index.
    init(copying other: TextDocument) {
        id = other.id
        name = other.name
        fileURL = other.fileURL
        encoding = other.encoding
        diskHash = other.diskHash
        needsFileSave = other.needsFileSave
        text = other.text
        body = other.body
        snapshot = other.snapshot
        revision = other.revision
    }

    func displayName(in language: InterfaceLanguage) -> String {
        guard fileURL == nil, name.hasPrefix(Self.draftNamePrefix), name.hasSuffix(Self.draftNameSuffix),
              let number = Int(name.dropFirst(Self.draftNamePrefix.count).dropLast(Self.draftNameSuffix.count))
        else { return name }
        return language.text("untitled", String(number))
    }

    func edit(_ value: TextSnapshot) {
        snapshot = value
        text = nil
        body = nil
        revision &+= 1
        needsFileSave = fileURL != nil
    }

    private static func read(_ url: URL) throws -> (TextSnapshot, TextEncoding, String) {
        var builder = TextBuilder()
        let info = try TextEncoding.read(from: url, reset: { builder = TextBuilder() }) {
            try builder.append($0)
        }
        return (try builder.finish(), info.encoding, info.hash)
    }

    func reload() throws {
        guard let fileURL, !needsFileSave else { return }
        let (value, format, hash) = try Self.read(fileURL)
        if diskHash != hash {
            text = nil
            body = nil
            revision &+= 1
        }
        snapshot = value
        encoding = format
        diskHash = hash
    }

    // Unselected and closed tabs can stay as references. Never discard an
    // unsaved snapshot unless a corresponding workspace body exists.
    func unload() {
        if text != nil || body != nil { snapshot = nil }
    }

    func loadDraft(in store: WorkspaceStore) throws {
        guard snapshot == nil else { return }
        if let text {
            snapshot = try TextSnapshot(text as NSString)
        } else if let body {
            let (value, format, hash) = try Self.read(store.bodyURL(body.id))
            guard format == .utf8BOM, hash == body.hash else { throw CocoaError(.fileReadCorruptFile) }
            snapshot = value
        } else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    // The file takes precedence only when there are no pending edits. A
    // missing or unreadable original can still open from its last checkpoint.
    func restore(in store: WorkspaceStore) throws -> Error? {
        if fileURL != nil, !needsFileSave {
            do {
                try reload()
                return nil
            } catch {
                try loadDraft(in: store)
                return error
            }
        }
        try loadDraft(in: store)
        return nil
    }

    func acceptRestore(_ loaded: TextDocument) {
        snapshot = loaded.snapshot
        guard !loaded.needsFileSave, loaded.revision != revision else { return }
        text = loaded.text
        body = loaded.body
        encoding = loaded.encoding
        diskHash = loaded.diskHash
        revision = loaded.revision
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
        guard let diskHash, let snapshot else { throw DocumentError.changedOnDisk }
        self.diskHash = try encoding.write(to: fileURL, checking: diskHash) { append in
            try snapshot.forEachChunk(append)
        }
        needsFileSave = false
    }

    func save(to url: URL) throws {
        let destination = url.standardizedFileURL.resolvingSymlinksInPath()
        if refersTo(destination) {
            try writeToCurrentFile()
            return
        }
        guard let snapshot else { throw CocoaError(.fileReadCorruptFile) }
        let hash = try TextEncoding.utf8.write(to: destination, checking: nil) { append in
            try snapshot.forEachChunk(append)
        }
        fileURL = destination
        name = destination.lastPathComponent
        encoding = .utf8
        diskHash = hash
        needsFileSave = false
    }

    func acceptSaveAs(_ saved: TextDocument) {
        fileURL = saved.fileURL
        name = saved.name
        encoding = saved.encoding
        diskHash = saved.diskHash
        needsFileSave = revision != saved.revision
    }

    fileprivate var bodyID: UUID? { body?.id }

    fileprivate func prepareBody(in store: WorkspaceStore) throws {
        if body != nil { return }
        if let text {
            if text.utf16.count <= Self.inlineLimit { return }
            // One-time migration from a 1.0 workspace with inline text.
            try loadDraft(in: store)
        }
        guard let snapshot else { throw CocoaError(.fileReadCorruptFile) }
        if snapshot.length <= Self.inlineLimit {
            text = try snapshot.read(NSRange(location: 0, length: snapshot.length))
        } else {
            let key = UUID()
            let hash = try TextEncoding.utf8BOM.write(to: store.bodyURL(key), checking: nil) { append in
                try snapshot.forEachChunk(append)
            }
            body = BodyReference(id: key, hash: hash)
            text = nil
        }
    }

    func acceptCheckpoint(_ saved: TextDocument, wroteFile: Bool) {
        guard fileURL == saved.fileURL else { return }
        // If typing continued while the old version was being saved, the
        // next write must compare against its new hash, but stay dirty.
        if wroteFile {
            diskHash = saved.diskHash
        }
        guard revision == saved.revision else { return }
        needsFileSave = saved.needsFileSave
        text = saved.text
        body = saved.body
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

    fileprivate init(copying other: WindowSession) {
        id = other.id
        tabs = other.tabs.map(TextDocument.init(copying:))
        selectedID = other.selectedID
        frame = other.frame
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

    var documents: [TextDocument] { windows.flatMap(\.tabs) + closedTabs }

    func checkpoint() -> WorkspaceState {
        WorkspaceState(nextUntitled: nextUntitled, windows: windows.map(WindowSession.init(copying:)),
                       closedTabs: closedTabs.map(TextDocument.init(copying:)), activeWindowID: activeWindowID)
    }

    mutating func newDocument() -> TextDocument {
        let document = TextDocument(untitledNumber: nextUntitled)
        nextUntitled += 1
        return document
    }
}

final class WorkspaceStore {
    let file: URL
    private let legacyFile: URL?
    private let directory: URL
    private var committed = Set<UUID>()

    init(file: URL? = nil) {
        if let file {
            self.file = file
            legacyFile = nil
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let development = Bundle.main.bundleIdentifier == "local.simpletxt.editor.development"
            let folder = support.appendingPathComponent(development ? "SimpleTxt Development" : "SimpleTxt",
                                                        isDirectory: true)
            self.file = folder.appendingPathComponent("Workspace-v2.json")
            legacyFile = folder.appendingPathComponent("Workspace.json")
        }
        directory = self.file.deletingPathExtension().appendingPathExtension("documents")
    }

    fileprivate func bodyURL(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension("txt")
    }

    private var source: URL {
        if let legacyFile, !FileManager.default.fileExists(atPath: file.path) { return legacyFile }
        return file
    }

    func load() throws -> WorkspaceState {
        let data: Data
        do {
            data = try Data(contentsOf: source, options: .mappedIfSafe)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return WorkspaceState()
        }
        let state = try JSONDecoder().decode(WorkspaceState.self, from: data)
        committed = Set(state.documents.compactMap(\.bodyID))
        return state
    }

    func save(_ state: WorkspaceState) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let documents = state.documents
        for document in documents { try document.prepareBody(in: self) }
        try JSONEncoder().encode(state).write(to: file, options: .atomic)
        // Reclaim only bodies that belonged to the previous successful
        // checkpoint. Never sweep unrecognized files or archived manifests.
        let live = Set(documents.compactMap(\.bodyID))
        for id in committed.subtracting(live) { try? manager.removeItem(at: bodyURL(id)) }
        committed = live
    }

    func preserveUnreadableFile() throws -> URL {
        let copy = file.deletingLastPathComponent()
            .appendingPathComponent("Workspace-\(UUID().uuidString).json")
        try FileManager.default.copyItem(at: source, to: copy)
        return copy
    }
}

// Save a recovery point before touching any original file. A crash between
// writes leaves a dirty draft. Identical on-disk content is safe to retry.
struct WorkspaceWrite {
    let documents: [TextDocument]
    var saved = false
    var workspaceError: Error?
    var fileErrors: [UUID: Error] = [:]
    var written = Set<UUID>()

    init(_ state: WorkspaceState, store: WorkspaceStore, canWriteWorkspace: Bool) {
        documents = state.documents
        if canWriteWorkspace {
            do {
                try store.save(state)
                saved = true
            } catch { workspaceError = error }
        }
        for document in documents where document.needsFileSave {
            do {
                try document.loadDraft(in: store)
                try document.writeToCurrentFile()
                written.insert(document.id)
            } catch { fileErrors[document.id] = error }
        }
        if saved, !written.isEmpty {
            do { try store.save(state) } catch { workspaceError = error }
        }
    }
}
