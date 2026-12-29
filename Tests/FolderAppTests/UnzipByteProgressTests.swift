import Foundation
import Testing
@testable import FolderApp

private actor ProgressLog {
    private(set) var reports: [FileOperationProgress] = []
    func append(_ report: FileOperationProgress) { reports.append(report) }
}

/// Unzipping one large archive used to show "0 of 1 items" and 0% until the
/// very end. It now counts the unpacked bytes.
@Test func unzippingReportsProgressInBytes() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("UnzipProgress-\(UUID().uuidString)")
    let folder = root.appendingPathComponent("Video", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let bigSize = 48 * 1_024 * 1_024
    var generator = SystemRandomNumberGenerator()
    var big = Data(count: bigSize)
    big.withUnsafeMutableBytes { buffer in
        let words = buffer.bindMemory(to: UInt64.self)
        for index in words.indices { words[index] = generator.next() }
    }
    try big.write(to: folder.appendingPathComponent("clip.bin"))
    try Data("small".utf8).write(to: folder.appendingPathComponent("note.txt"))

    let service = FileOperationService()
    let archive = try #require(await service.compress([folder]).succeeded.first?.destination)
    try FileManager.default.removeItem(at: folder)
    let expectedTotal = Int64(bigSize + 5)
    #expect(FileOperationService.unpackedByteCount(of: archive) == expectedTotal)

    let log = ProgressLog()
    let report = await service.extract([archive]) { await log.append($0) }
    let reports = await log.reports

    #expect(report.allSucceeded)
    #expect(reports.allSatisfy { $0.totalBytes == expectedTotal })
    #expect(reports.last?.completedBytes == expectedTotal)
    #expect(reports.last?.fractionCompleted == 1)
    #expect(zip(reports, reports.dropFirst()).allSatisfy { $0.completedBytes <= $1.completedBytes },
            "Progress never runs backwards")
    #expect(try Data(contentsOf: folder.appendingPathComponent("clip.bin")) == big)
}

@Test func writtenBytesCountFilesInSubfolders() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("Written-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root.appendingPathComponent("Sub"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try Data(count: 1_000).write(to: root.appendingPathComponent("a.bin"))
    try Data(count: 234).write(to: root.appendingPathComponent("Sub/b.bin"))

    #expect(FileOperationService.writtenByteCount(in: root) == 1_234)
}

@Test func anUnreadableArchiveFallsBackToCountingArchives() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("broken-\(UUID().uuidString).zip")
    try Data("not a zip".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }

    #expect(FileOperationService.unpackedByteCount(of: file) == 0)
}
