import Foundation
import Testing
@testable import FolderApp

@MainActor
@Test func renamingASearchResultRenamesTheFileAndUpdatesTheResult() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("SearchRename-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let original = root.appendingPathComponent("draft report.txt")
    try Data("content".utf8).write(to: original)

    let search = SearchViewModel()
    let item = try FileSystemItem(from: original)
    search.searchResults = [item]
    search.isSearchActive = true

    search.beginRename(item)
    #expect(search.renamingResult?.id == item.id)
    #expect(search.renameText == "draft report.txt")

    search.renameText = "final report.txt"
    search.commitRename(operations: FileOperationCoordinator(service: FileOperationService()))
    #expect(search.renamingResult == nil, "The dialog closes right away")

    let renamed = root.appendingPathComponent("final report.txt")
    let deadline = Date().addingTimeInterval(3)
    while search.searchResults.first?.name != "final report.txt" && Date() < deadline {
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    #expect(FileManager.default.fileExists(atPath: renamed.path))
    #expect(!FileManager.default.fileExists(atPath: original.path))
    #expect(search.searchResults.first?.path.standardizedFileURL == renamed.standardizedFileURL)
    #expect(search.searchResults.first?.id == item.id)
    #expect(search.selectedItems == [item.id])
}

@MainActor
@Test func cancellingOrKeepingTheNameChangesNothing() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("SearchRenameKeep-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("keep.txt")
    try Data("x".utf8).write(to: file)
    let search = SearchViewModel()
    let item = try FileSystemItem(from: file)
    search.searchResults = [item]
    let coordinator = FileOperationCoordinator(service: FileOperationService())

    search.beginRename(item)
    search.cancelRename()
    #expect(search.renamingResult == nil)

    search.beginRename(item)
    search.commitRename(operations: coordinator)
    #expect(!coordinator.isProcessing, "An unchanged name starts no file operation")
    #expect(FileManager.default.fileExists(atPath: file.path))
}
