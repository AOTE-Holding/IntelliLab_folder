import Foundation
import Testing
@testable import FolderApp

/// Many small files used to redraw the browser once per file, which made
/// compressing five times slower than the archive work itself.
@MainActor
@Test func compressingManySmallFilesPublishesProgressSparingly() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("Throttle-\(UUID().uuidString)")
    let folder = root.appendingPathComponent("Many", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    for index in 0..<2_000 {
        try Data("file \(index)".utf8).write(to: folder.appendingPathComponent("\(index).txt"))
    }

    let coordinator = FileOperationCoordinator(service: FileOperationService())
    var updates: [FileOperationProgress] = []
    let observation = coordinator.$progress.compactMap { $0 }.sink { updates.append($0) }
    defer { observation.cancel() }

    let started = Date()
    coordinator.compress([folder])
    let deadline = Date().addingTimeInterval(60)
    while coordinator.isProcessing && Date() < deadline {
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    let elapsed = Date().timeIntervalSince(started)

    #expect(!coordinator.isProcessing)
    #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("Many.zip").path))
    // At most about ten per second, plus the first and the final value.
    #expect(Double(updates.count) <= elapsed * 10 + 3, "\(updates.count) updates in \(elapsed) s")
    #expect(updates.first?.completed == 0)
    #expect(updates.last.map { $0.completed == $0.total } == true, "The final count is always shown")
}
