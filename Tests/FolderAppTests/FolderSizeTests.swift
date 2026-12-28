import Foundation
import Testing
@testable import FolderApp

@Test func aFolderMeasuresEverythingInsideItIncludingHiddenFiles() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("Measure-\(UUID().uuidString)")
    let nested = root.appendingPathComponent("Nested", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try Data(count: 1_000).write(to: root.appendingPathComponent("a.bin"))
    try Data(count: 2_500).write(to: nested.appendingPathComponent("b.bin"))
    try Data(count: 10).write(to: root.appendingPathComponent(".hidden"))

    let summary = try FileSystemService.measureFolder(at: root)

    #expect(summary.logicalBytes == 3_510)
    #expect(summary.itemCount == 4, "a.bin, .hidden, Nested and Nested/b.bin")
    #expect(summary.allocatedBytes >= summary.logicalBytes)
}

@Test func aSymbolicLinkIsCountedButNotFollowed() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("MeasureLink-\(UUID().uuidString)")
    let target = FileManager.default.temporaryDirectory.appendingPathComponent("MeasureTarget-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    defer {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: target)
    }
    try Data(count: 50_000).write(to: target.appendingPathComponent("big.bin"))
    try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: target)

    let summary = try FileSystemService.measureFolder(at: root)

    #expect(summary.itemCount == 1)
    #expect(summary.logicalBytes == 0)
}

@Test func measuringStopsWhenCancelled() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("MeasureCancel-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    for index in 0..<50 { try Data(count: 1).write(to: root.appendingPathComponent("\(index)")) }

    let task = Task.detached {
        withUnsafeCurrentTask { $0?.cancel() }
        return try FileSystemService.measureFolder(at: root)
    }

    await #expect(throws: CancellationError.self) { try await task.value }
}
