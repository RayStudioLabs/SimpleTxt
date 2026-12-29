import Foundation

@main
enum WorkspaceTests {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let url = root.appendingPathComponent("测试.txt")
        let file = root.appendingPathComponent("Workspace.json")
        let store = WorkspaceStore(file: file)
        var state = try store.load()
        let input = String(repeating: "行 😀\r\nε\r康\n", count: 30_000)
        let expected = try TextEncoding.utf16BE.encode(input)
        try expected.write(to: url)
        let document = try TextDocument(fileURL: url)
        let window = WindowSession(document: document)
        state.windows.append(window)
        let draft = state.newDocument()
        let draftText = "\u{FEFF}\0" + input + "\u{FEFF}"
        draft.edit(try TextSnapshot(draftText as NSString))
        state.closedTabs = [draft]
        try store.save(state)
        let directory = root.appendingPathComponent("Workspace.documents")
        func bodies() throws -> Set<String> { Set(try manager.contentsOfDirectory(atPath: directory.path)) }
        let first = try bodies()
        let size = try Data(contentsOf: file).count
        precondition(first.count == 2 && size < 2048)
        try store.save(state.checkpoint())
        let unchanged = try bodies()
        precondition(unchanged == first)
        let restored = try store.load()
        precondition(restored.documents.allSatisfy { $0.snapshot == nil })
        let reopened = restored.closedTabs[0]
        try reopened.loadDraft(in: store)
        try compare(reopened, draftText)
        let orphan = root.appendingPathComponent("Workspace.documents/unrelated")
        try Data().write(to: orphan)
        print("Manifest", size, "bytes. Large bodies reused, lazy load and mixed line endings passed.")

        let edit = try document.snapshot!.replacing(NSRange(location: 0, length: 1), with: TextSnapshot("第"))
        document.edit(edit)
        let checkpoint = state.checkpoint()
        let later = try edit.replacing(NSRange(location: edit.length, length: 0), with: TextSnapshot("尾"))
        document.edit(later)
        let firstWrite = WorkspaceWrite(checkpoint, store: store, canWriteWorkspace: true)
        precondition(firstWrite.fileErrors.isEmpty && firstWrite.saved)
        document.acceptCheckpoint(firstWrite.documents[0], wroteFile: firstWrite.written.contains(document.id))
        precondition(document.needsFileSave)
        let disk1 = try Data(contentsOf: url)
        let expected1 = try TextEncoding.utf16BE.encode("第" + input.dropFirst())
        precondition(disk1 == expected1)
        let second = WorkspaceWrite(state.checkpoint(), store: store, canWriteWorkspace: true)
        precondition(second.fileErrors.isEmpty && second.saved && second.written.contains(document.id))
        document.acceptCheckpoint(second.documents[0], wroteFile: true)
        precondition(!document.needsFileSave)
        let disk2 = try Data(contentsOf: url)
        let expected2 = try TextEncoding.utf16BE.encode("第" + input.dropFirst() + "尾")
        precondition(disk2 == expected2 && manager.fileExists(atPath: orphan.path))
        let retained = try bodies()
        precondition(retained.count == 3)
        print("Delayed autosave, second edit, UTF-16BE bytes and scoped cleanup passed.")

        let other = Data("external change".utf8)
        try other.write(to: url)
        document.edit(try TextSnapshot(input as NSString))
        let conflict = WorkspaceWrite(state.checkpoint(), store: store, canWriteWorkspace: true)
        precondition(conflict.saved && conflict.fileErrors[document.id] != nil)
        let preserved = try Data(contentsOf: url)
        precondition(preserved == other)
        let dirty = try store.load().documents[0]
        precondition(dirty.needsFileSave)
        let issue = try dirty.restore(in: store)
        precondition(issue == nil)
        try compare(dirty, input)
        let copy = root.appendingPathComponent("copy.txt")
        try dirty.save(to: copy)
        let saved = try Data(contentsOf: copy)
        precondition(saved == Data(input.utf8))
        let clean = WorkspaceState(windows: [WindowSession(document: dirty)])
        try store.save(clean)
        try manager.removeItem(at: copy)
        let missing = try store.load().documents[0]
        let missingError = try missing.restore(in: store)
        precondition(missingError != nil)
        try compare(missing, input)
        print("Conflict, dirty recovery, Save As and fallback after external deletion passed.")

        let legacy = root.appendingPathComponent("legacy.json")
        let id = UUID().uuidString
        let original: [String: Any] = ["nextUntitled": 7, "windows": [], "closedTabs": [
            ["id": id, "name": "未命名6.txt", "encoding": "utf8", "needsFileSave": false, "text": draftText]
        ]]
        try JSONSerialization.data(withJSONObject: original).write(to: legacy)
        let legacyStore = WorkspaceStore(file: legacy)
        let old = try legacyStore.load()
        try legacyStore.save(old)
        let migrated = try legacyStore.load().closedTabs[0]
        try migrated.loadDraft(in: legacyStore)
        try compare(migrated, draftText)
        let legacySize = try Data(contentsOf: legacy).count
        precondition(legacySize < 1024 && old.nextUntitled == 7)
        let refs = try manager.contentsOfDirectory(at: root.appendingPathComponent("legacy.documents"),
                                                  includingPropertiesForKeys: nil)
        let corrupt = try legacyStore.load().closedTabs[0]
        try Data("wrong".utf8).write(to: refs[0])
        do {
            try corrupt.loadDraft(in: legacyStore)
            preconditionFailure("damaged body accepted")
        } catch {
            precondition(corrupt.snapshot == nil)
        }
        print("Legacy workspace migration and damaged body detection passed.")
    }

    static func compare(_ doc: TextDocument, _ expected: String) throws {
        let value = try doc.snapshot!.read(NSRange(location: 0, length: doc.snapshot!.length))
        precondition(value.utf8.elementsEqual(expected.utf8))
    }
}
