import AppKit

@main
enum SimpleTxtTests {
    @MainActor static func main() throws {
        switch CommandLine.arguments.dropFirst().first {
        case "snapshot": try TextSnapshotTests.main()
        case "codec": try TextFileTests.main()
        case "workspace": try WorkspaceTests.main()
        case "find": try PagedFindTests.main()
        case "editor": try EditorTests.main()
        case "viewport": try ViewportTests.main()
        case "session": try SessionTests.main()
        case "tabs": try TabTests.main()
        case "baseline", "paste", "open", "single", "migration": try LargeFileTests.run(CommandLine.arguments[1])
        default: fatalError("Use ./test-mac.sh to run the test suites.")
        }
    }
}
